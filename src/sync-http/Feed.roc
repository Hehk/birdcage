import events.SessionEvent
import events.Sync
import uuid.Uuid

Feed := [].{
	EventRow : { event_id : I64, event_key : Str, created_at : Str, version : I64, data : Str }
	EventPage : { items : List(EventRow), has_more : Bool }

	pagination : Dict(Str, Str) -> Try({ after : I64, limit : U8 }, [InvalidPage])
	pagination = |query| {
		if !query.keys().all(|key| key == "after" or key == "limit") {
			return Err(InvalidPage)
		}
		after_text = query.get("after") ?? "0"
		limit_text = query.get("limit") ?? "50"
		if !decimal(after_text) or !decimal(limit_text) {
			return Err(InvalidPage)
		}
		after = I64.from_str(after_text).map_err(|_| InvalidPage)?
		limit = U8.from_str(limit_text).map_err(|_| InvalidPage)?
		if limit < 1 or limit > 100 {
			return Err(InvalidPage)
		}
		Ok({ after, limit })
	}

	fetch_size : U8 -> I64
	fetch_size = |limit| limit.to_i64() + 1

	event_page : List(EventRow), U8 -> EventPage
	event_page = |rows, limit| {
		count = limit.to_u64()
		if rows.len() > count {
			{ items: rows.sublist({ start: 0, len: count }), has_more: True }
		} else {
			{ items: rows, has_more: False }
		}
	}

	encode_page : EventPage -> Str
	encode_page = |{ items, has_more }| {
		# SQLite checks json_valid(data); copy the payload without changing nested numbers.
		rows = items.map(
			|{ event_id, event_key, created_at, version, data }| {
				"{\"event_id\":\"${event_id.to_str()}\",\"event_key\":${Json.to_str(event_key)},\"created_at\":${Json.to_str(created_at)},\"version\":${version.to_str()},\"data\":${data}}"
			},
		)
		"{\"items\":[${Str.join_with(rows, ",")}],\"has_more\":${Json.to_str(has_more)}}"
	}

	target : I64 -> Str
	target = |after| "/events?after=${after.to_str()}"

	decode_page : Str -> Try(Sync.Batch, [InvalidBatch])
	decode_page = |raw| {
		parsed : Try({ items : List({ event_id : Str, event_key ?: Str, created_at ?: Str, version : I64, data : SessionEvent.Encoded(_, _) }), has_more : Bool }, _)
		parsed = Json.parse(raw)
		{ items, has_more } = parsed.map_err(|_| InvalidBatch)?
		var $events = []
		for item in items {
			if !decimal(item.event_id) {
				return Err(InvalidBatch)
			}
			event_id = I64.from_str(item.event_id).map_err(|_| InvalidBatch)?
			event_key = match item.?event_key {
				Ok(key) if Uuid.is_canonical(key) => Some(key)
				Ok(_) => return Err(InvalidBatch)
				Err(MissingField) => None
			}
			event = SessionEvent.decode_nested(item.version, item.data).map_err(|_| InvalidBatch)?
			if event_id <= 0 or !valid_event(event_id, event) {
				return Err(InvalidBatch)
			}
			created_at = match item.?created_at {
				Ok(stamp) => Some(stamp)
				Err(MissingField) => None
			}
			$events = $events.append({ event_id, event_key, created_at, version: item.version, event })
		}
		Ok({ events: $events, has_more })
	}
}

valid_event : I64, SessionEvent.Event -> Bool
valid_event = |id, event| match event {
	UserReceived({ client_message_id, .. }) | DirectSubmitted({ client_message_id, .. }) => valid_client_key(client_message_id)
	InstructionReceived({ client_message_id, source, .. }) => source > 0 and source < id and valid_client_key(client_message_id)
	_ => True
}

valid_client_key : SessionEvent.Option(Str) -> Bool
valid_client_key = |key| match key {
	Some(text) => Uuid.canonical(text).is_ok()
	None => True
}

decimal : Str -> Bool
decimal = |text| !text.is_empty() and text.to_utf8().all(|byte| byte >= 48 and byte <= 57)

expect Feed.pagination(Dict.empty()) == Ok({ after: 0, limit: 50 })
expect Feed.pagination(Dict.single("after", "9223372036854775807")) == Ok({ after: 9223372036854775807, limit: 50 })
expect Feed.pagination(Dict.single("limit", "1")) == Ok({ after: 0, limit: 1 })
expect Feed.pagination(Dict.single("after", "0008").insert("limit", "100")) == Ok({ after: 8, limit: 100 })
expect {
	bad_after = ["", "-1", "-0", "+1", " 1", "1.0", "0x1", "1_0", "9223372036854775808"]
	bad_limit = ["", "0", "101", "+1", "1.5", "257"]
	[
		bad_after.all(|value| Feed.pagination(Dict.single("after", value)) == Err(InvalidPage)),
		bad_limit.all(|value| Feed.pagination(Dict.single("limit", value)) == Err(InvalidPage)),
		Feed.pagination(Dict.single("session_id", "router")) == Err(InvalidPage),
	].all(|check| check)
}

expect {
	rows = [2, 8, 21].map(|event_id| { event_id, event_key: "00000000-0000-4000-8000-000000000001", created_at: "now", version: 1, data: "{}" })
	page = Feed.event_page(rows, 2)
	[
		page.items.map(|row| row.event_id) == [2, 8],
		page.has_more,
		Feed.event_page(rows, 3) == { items: rows, has_more: False },
		Feed.event_page([], 2) == { items: [], has_more: False },
	].all(|check| check)
}

expect {
	decoded : Try({ items : List(Str), has_more : Bool }, _)
	decoded = Json.parse(Feed.encode_page({ items: [], has_more: False }))
	decoded == Ok({ items: [], has_more: False })
}

expect {
	created_at = "stamp\"\\\n"
	data = "{ \"session_id\": \"worker\", \"payload\": {\"input_id\": 9007199254740993} }"
	event_key = "key\"\\\n"
	body = Feed.encode_page({ items: [{ event_id: 9007199254740995, event_key, created_at, version: 2, data }], has_more: True })
	decoded : Try({ items : List({ event_id : Str, event_key : Str, created_at : Str, version : I64, data : { session_id : Str, payload : { input_id : I64 } } }), has_more : Bool }, _)
	decoded = Json.parse(body)
	decoded == Ok({ items: [{ event_id: "9007199254740995", event_key, created_at, version: 2, data: { session_id: "worker", payload: { input_id: 9007199254740993 } } }], has_more: True }) and body.contains(data)
}

expect Feed.target(9223372036854775807) == "/events?after=9223372036854775807"

expect {
	raw = "{\"items\":[{\"event_id\":\"9007199254740999\",\"version\":1,\"data\":{\"kind\":\"InstructionReceived\",\"payload\":{\"session_id\":\"worker\",\"source\":9007199254740993,\"content\":\"go\",\"client_message_id\":\"01234567-89AB-4CDE-8F01-23456789ABCD\"}}}],\"has_more\":false}"
	event = InstructionReceived({ session_id: "worker", source: 9007199254740993, content: "go", client_message_id: Some("01234567-89AB-4CDE-8F01-23456789ABCD") })
	Feed.decode_page(raw) == Ok({ events: [{ event_id: 9007199254740999, event_key: None, created_at: None, version: 1, event }], has_more: False })
}

decode_row : Str, I64, Str, Str -> Try(Sync.Batch, [InvalidBatch])
decode_row = |id, version, extra, data| Feed.decode_page("{\"items\":[{\"event_id\":${id},\"version\":${version.to_str()},\"data\":${data}${extra}}],\"has_more\":false}")

expect {
	data = "{\"kind\":\"SessionDeleted\",\"payload\":{\"session_id\":\"worker\"}}"
	bad_ids = ["", "0", "-1", "+2", "1_0", "1.0", "9223372036854775808"]
	bad_fields = [",\"event_key\":\"bad\"", ",\"event_key\":\"01234567-89AB-4CDE-8F01-23456789ABCD\"", ",\"event_key\":null", ",\"created_at\":42"]
	[
		bad_ids.all(|id| decode_row(Json.to_str(id), 1, "", data) == Err(InvalidBatch)),
		decode_row("2", 1, "", data) == Err(InvalidBatch),
		decode_row("\"2\"", 2, "", data) == Err(InvalidBatch),
		decode_row("\"2\"", 1, "", "null") == Err(InvalidBatch),
		bad_fields.all(|extra| decode_row("\"2\"", 1, extra, data) == Err(InvalidBatch)),
		Feed.decode_page("not JSON") == Err(InvalidBatch),
	].all(|check| check)
}

expect {
	["0", "3"].all(
		|source| {
			data = "{\"kind\":\"InstructionReceived\",\"payload\":{\"session_id\":\"worker\",\"source\":${source},\"content\":\"go\"}}"
			decode_row("\"3\"", 1, "", data) == Err(InvalidBatch)
		},
	) and decode_row("\"3\"", 1, "", "{\"kind\":\"UserReceived\",\"payload\":{\"session_id\":\"router\",\"content\":\"go\",\"client_message_id\":\"bad\"}}") == Err(InvalidBatch)
}
