import events.Sync
import http.Feed

Replay := []

start = 9007199254740991.I64

first_id = 9007199254740993.I64

second_id = 9007199254740996.I64

last_id = 9007199254741002.I64

row : I64, Str, Str -> Feed.EventRow
row = |event_id, event_key, data| { event_id, event_key, data, created_at: "stamp", version: 1 }

first = row(first_id, "00000000-0000-4000-8000-000000000001", "{\"kind\":\"TurnStarted\",\"payload\":{\"session_id\":\"router\",\"input_id\":9007199254740991}}")

second = row(second_id, "00000000-0000-4000-8000-000000000002", "{\"kind\":\"UserReceived\",\"payload\":{\"session_id\":\"router\",\"content\":\"hello\"}}")

last = row(last_id, "00000000-0000-4000-8000-000000000003", "{\"kind\":\"ReasoningReceived\",\"payload\":{\"session_id\":\"router\",\"turn_id\":9007199254740993,\"parent_id\":9007199254740993,\"content\":\"internal\"}}")

expected : List(Sync.Entry)
expected = [
	{ event_id: 9007199254740993, event_key: Some("00000000-0000-4000-8000-000000000001"), created_at: Some("stamp"), version: 1, event: TurnStarted({ session_id: "router", input_id: 9007199254740991 }) },
	{ event_id: 9007199254740996, event_key: Some("00000000-0000-4000-8000-000000000002"), created_at: Some("stamp"), version: 1, event: UserReceived({ session_id: "router", content: "hello", client_message_id: None }) },
	{ event_id: 9007199254741002, event_key: Some("00000000-0000-4000-8000-000000000003"), created_at: Some("stamp"), version: 1, event: ReasoningReceived({ session_id: "router", turn_id: 9007199254740993, parent_id: 9007199254740993, content: "internal" }) },
]

feed : (Sync, Sync.Effect), I64, List(Feed.EventRow) -> Try((Sync, U64, Sync.Effect), Str)
feed = |(fetching, effect), after, rows| {
	(id, requested) = match effect {
		Fetch(token, cursor) if cursor == after => (token, cursor)
		_ => return Err("Expected Fetch after ${after.to_str()}, got ${Str.inspect(effect)}")
	}
	# Two-row pages keep the entire expected trace literal. Rows are supplied in query order.
	query = match Feed.target(requested).split_on("?after=") {
		["/events", cursor] => Dict.single("after", cursor).insert("limit", "2")
		_ => return Err("Unexpected feed target")
	}
	page = Feed.pagination(query).map_err(Str.inspect)?
	if page.after != after or page.limit != 2 or Feed.fetch_size(page.limit) != 3 {
		return Err("Unexpected pagination: ${Str.inspect(page)}")
	}
	batch = Feed.decode_page(Feed.encode_page(Feed.event_page(rows, page.limit)))
	(next, result) = Sync.update(fetching, BatchResult(id, batch))
	Ok((next, id, result))
}

offer : (Sync, Sync.Effect), I64, List(Feed.EventRow), I64, Bool -> Try((Sync, U64, Sync.Page), Str)
offer = |fetch, after, rows, cursor, has_more| {
	(applying, id, effect) = feed(fetch, after, rows)?
	if Sync.cursor(applying) != after {
		return Err("Cursor advanced before ACK")
	}
	match effect {
		Apply(token, page) if token == id and page.cursor == cursor and page.has_more == has_more => Ok((applying, id, page))
		_ => Err("Unexpected page after ${after.to_str()}: ${Str.inspect(effect)}")
	}
}

replay : Bool -> Try((I64, List(Sync.Entry)), Str)
replay = |restart| {
	(applying, first_token, prefix) = offer(Sync.update(Sync.init(start), Sync), start, [first, second, last], second_id, True)?
	follow = Sync.update(applying, ApplyResult(first_token, True))
	(pending, token, suffix) = offer(follow, second_id, [last], last_id, False)?
	(final_page, final_token, accepted) = if restart {
		(failed, effect) = Sync.update(pending, ApplyResult(token, False))
		if effect != Failed(ApplyFailure) or Sync.cursor(failed) != second_id {
			return Err("Failed ACK changed the committed cursor")
		}
		offer(Sync.update(Sync.init(Sync.cursor(failed)), Sync), second_id, [last], last_id, False)?
	} else {
		(pending, token, suffix)
	}
	(committed, ack) = Sync.update(final_page, ApplyResult(final_token, True))
	if ack != Synced(last_id) or Sync.cursor(committed) != last_id {
		return Err("Successful ACK did not commit the last ID")
	}
	(done, _, tail) = feed(Sync.update(committed, Sync), last_id, [])?
	if tail != Synced(last_id) or Sync.cursor(done) != last_id {
		return Err("Empty tail did not finish at the committed cursor")
	}
	Ok((Sync.cursor(done), prefix.events.concat(accepted.events)))
}

expect replay(False) == Ok((9007199254741002, expected))
expect replay(True) == Ok((9007199254741002, expected))
