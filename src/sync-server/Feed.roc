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
	bad_after.all(|value| Feed.pagination(Dict.single("after", value)) == Err(InvalidPage)) and
		bad_limit.all(|value| Feed.pagination(Dict.single("limit", value)) == Err(InvalidPage)) and
			Feed.pagination(Dict.single("session_id", "router")) == Err(InvalidPage)
}

expect {
	rows = [2, 8, 21].map(|event_id| { event_id, event_key: "00000000-0000-4000-8000-000000000001", created_at: "now", version: 1, data: "{}" })
	page = Feed.event_page(rows, 2)
	page.items.map(|row| row.event_id) == [2, 8] and page.has_more and
		Feed.event_page(rows, 3) == { items: rows, has_more: False } and
			Feed.event_page([], 2) == { items: [], has_more: False }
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
