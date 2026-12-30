import http.HttpClient
import server.Feed

Replay := [].{
	Exchange : { id : U64, after : I64, limit : U8, fetched : U64, body : Str, action : HttpClient.Action }

	# Stand-in for the listener and SQL only. Both sides of the wire are production code.
	get : List(Feed.EventRow), HttpClient.Effect -> Try(Exchange, [ExpectedGet, InvalidTarget, InvalidPage])
	get = |rows, effect| {
		(id, target) = match effect {
			Get(request_id, path) => (request_id, path)
			_ => return Err(ExpectedGet)
		}
		query = match target.split_on("?") {
			["/events", raw] => match raw.split_on("=") {
				[key, value] if key == "after" => Dict.single(key, value)
				_ => return Err(InvalidTarget)
			}
			_ => return Err(InvalidTarget)
		}
		{ after, limit } = Feed.pagination(query)?
		count = Feed.fetch_size(limit).to_u64_try().map_err(|_| InvalidPage)?
		selected = rows.keep_if(|row| row.event_id > after).take_first(count)
		body = Feed.encode_page(Feed.event_page(selected, limit))
		Ok({ id, after, limit, fetched: selected.len(), body, action: HttpResult(id, Response({ status: 200, body: body.to_utf8() })) })
	}
}

worker = "91929394-9596-4fab-bfcd-aabbccddeeff"

row : I64, Str, Str, Str -> Feed.EventRow
row = |event_id, event_key, kind, payload| { event_id, event_key, created_at: "stamp", version: 1, data: "{\"kind\":\"${kind}\",\"payload\":${payload}}" }

Fixture : { rows : List(Feed.EventRow), entries : List(HttpClient.Entry) }

fixture : I64 -> Fixture
fixture = |length| {
	var $index = 1.I64
	var $rows = []
	var $entries = []
	while $index <= length {
		id = 9007199254740990 + $index * 3
		stamp = "stamp-${$index.to_str()}"
		key = "00000000-0000-4000-8000-00000000${(1000 + $index).to_str()}"
		(kind, payload, event) = match $index {
			1 => ("SessionCreated", "{\"session_id\":\"${worker}\",\"kind\":\"Worker\",\"title\":{\"Some\":\"Inbox\"}}", SessionCreated({ session_id: worker, kind: Worker, title: Some("Inbox") }))
			50 => ("UserReceived", "{\"session_id\":\"router\",\"content\":\"hello\"}", UserReceived({ session_id: "router", content: "hello", client_message_id: None }))
			101 => ("SessionDeleted", "{\"session_id\":\"${worker}\"}", SessionDeleted({ session_id: worker }))
			_ => ("TurnStarted", "{\"session_id\":\"${worker}\",\"input_id\":9007199254740993}", TurnStarted({ session_id: worker, input_id: 9007199254740993 }))
		}
		$rows = $rows.append({ ..row(id, key, kind, payload), created_at: stamp })
		$entries = $entries.append({ event_id: id, event_key: Some(key), created_at: Some(stamp), version: 1, event })
		$index = $index + 1
	}
	{ rows: $rows, entries: $entries }
}

Offer : { fetched : U64, cursor : I64, has_more : Bool, changes : List(HttpClient.Change) }

Trace : { cursor : I64, changes : List(HttpClient.Change) }

fetch : List(Feed.EventRow), (HttpClient, HttpClient.Effect), I64, U64 -> Try((HttpClient, Replay.Exchange, HttpClient.Effect), Str)
fetch = |rows, (fetching, get), after, fetched| {
	exchange = Replay.get(rows, get).map_err(|err| "GET after ${after.to_str()}: ${Str.inspect(err)} (${Str.inspect(get)})")?
	actual = (exchange.after, exchange.limit, exchange.fetched)
	if actual != (after, 50, fetched) {
		return Err("GET after ${after.to_str()} expected default limit 50 and ${fetched.to_str()} rows, got ${Str.inspect(actual)}")
	}
	(state, effect) = HttpClient.update(fetching, exchange.action)
	Ok((state, exchange, effect))
}

replay : Fixture, List(Offer), HttpClient.Optional(U64), List(U64) -> Try(Trace, Str)
replay = |{ rows, entries }, offers, restart_after, fail_at| {
	var $step = HttpClient.update(HttpClient.init(0), Sync)
	var $after = 0.I64
	var $page_number = 1.U64
	var $trace = []
	for offer in offers {
		page_entries = entries.sublist({ start: ($page_number - 1) * 50, len: 50 })
		items = page_entries.map(|entry| { event_id: entry.event_id.to_str() })
		expected_wire = { has_more: offer.has_more, items }
		expected_page = { cursor: offer.cursor, has_more: offer.has_more, changes: offer.changes, events: page_entries }
		var $failed_id = None
		attempts = if fail_at.contains($page_number) {
			[False, True]
		} else {
			[True]
		}
		for success in attempts {
			(applying, exchange, effect) = fetch(rows, $step, $after, offer.fetched)?
			wire : Try({ has_more : Bool, items : List({ event_id : Str }) }, _)
			wire = Json.parse(exchange.body)
			if wire != Ok(expected_wire) {
				return Err("Wire page ${$page_number.to_str()} after ${$after.to_str()}: ${Str.inspect(wire)}, expected ${Str.inspect(expected_wire)}")
			}
			page = match effect {
				Apply(id, actual) if id == exchange.id and actual == expected_page => actual
				_ => return Err("Apply after ${$after.to_str()}: ${Str.inspect(effect)}")
			}
			if HttpClient.cursor(applying) != $after or $failed_id == Some(exchange.id) {
				return Err("Apply after ${$after.to_str()} advanced before ACK or reused a failed ID")
			}
			(committed, ack) = HttpClient.update(applying, ApplyResult(exchange.id, success))
			if !success {
				if ack != Failed(ApplyFailure) or HttpClient.cursor(committed) != $after {
					return Err("Failed ACK after ${$after.to_str()}: ${Str.inspect(ack)}, cursor ${HttpClient.cursor(committed).to_str()}")
				}
				$failed_id = Some(exchange.id)
				$step = HttpClient.update(committed, Sync)
			} else {
				if HttpClient.cursor(committed) != offer.cursor {
					return Err("ACK after ${$after.to_str()} saved ${HttpClient.cursor(committed).to_str()}, expected ${offer.cursor.to_str()}")
				}
				$trace = $trace.concat(page.changes)
				$after = offer.cursor
				$step = match ack {
					Get(id, path) if offer.has_more and id != exchange.id and path == "/events?after=${offer.cursor.to_str()}" => (committed, ack)
					Synced(cursor) if !offer.has_more and cursor == offer.cursor => HttpClient.update(committed, Sync)
					_ => return Err("ACK at ${offer.cursor.to_str()}: ${Str.inspect(ack)}")
				}
				if restart_after == Some($page_number) {
					$step = HttpClient.update(HttpClient.init(HttpClient.cursor(committed)), Sync)
				}
			}
		}
		$page_number = $page_number + 1
	}
	(done, tail, effect) = fetch(rows, $step, $after, 0)?
	if effect != Synced($after) or HttpClient.cursor(done) != $after or tail.body != "{\"items\":[],\"has_more\":false}" {
		return Err("Empty tail after ${$after.to_str()}: ${Str.inspect(effect)}, body ${tail.body}")
	}
	Ok({ cursor: HttpClient.cursor(done), changes: $trace })
}

run_cases : {} -> Try({}, Str)
run_cases = |_| {
	created : HttpClient.Change
	created = { event_id: 9007199254740993, session_id: worker, kind: Worker(Some("Inbox")) }
	message : HttpClient.Change
	message = { event_id: 9007199254741140, session_id: "router", kind: User({ content: "hello", client_message_id: None, destination_session_id: None }) }
	deleted : HttpClient.Change
	deleted = { event_id: 9007199254741293, session_id: worker, kind: Delete }
	first = { fetched: 51, cursor: 9007199254741140, has_more: True, changes: [created, message] }
	cases = [
		(0, [], None, [], { cursor: 0, changes: [] }),
		(1, [{ fetched: 1, cursor: 9007199254740993, has_more: False, changes: [created] }], Some(1), [1], { cursor: 9007199254740993, changes: [created] }),
		(50, [{ ..first, fetched: 50, has_more: False }], Some(1), [], { cursor: 9007199254741140, changes: [created, message] }),
		(51, [first, { fetched: 1, cursor: 9007199254741143, has_more: False, changes: [] }], Some(1), [2], { cursor: 9007199254741143, changes: [created, message] }),
		(100, [first, { fetched: 50, cursor: 9007199254741290, has_more: False, changes: [] }], Some(2), [1], { cursor: 9007199254741290, changes: [created, message] }),
		(101, [first, { fetched: 51, cursor: 9007199254741290, has_more: True, changes: [] }, { fetched: 1, cursor: 9007199254741293, has_more: False, changes: [deleted] }], Some(2), [2, 3], { cursor: 9007199254741293, changes: [created, message, deleted] }),
	]
	for (length, offers, cut, failures, expected) in cases {
		seeded = fixture(length)
		fresh = replay(seeded, offers, None, []).map_err(|err| "${length.to_str()} rows, fresh: ${err}")?
		resumed = replay(seeded, offers, cut, failures).map_err(|err| "${length.to_str()} rows, restarted: ${err}")?
		if fresh != expected or resumed != expected {
			return Err("${length.to_str()} rows: expected ${Str.inspect(expected)}, fresh ${Str.inspect(fresh)}, restarted ${Str.inspect(resumed)}")
		}
	}
	Ok({})
}

expect match run_cases({}) {
	Ok({}) => True
	Err(detail) => {
		dbg detail
		False
	}
}

# Independent wire golden: event_id is a string, but the large nested source is a number.
wire_golden = "{\"items\":[{\"event_id\":\"9007199254740999\",\"event_key\":\"00000000-0000-4000-8000-000000000099\",\"created_at\":\"stamp\\\"\\\\\\n\",\"version\":1,\"data\":{\"kind\":\"InstructionReceived\",\"payload\":{\"session_id\":\"91929394-9596-4fab-bfcd-aabbccddeeff\",\"source\":9007199254740993,\"content\":\"go\"}}}],\"has_more\":false}"

wire_round_trip = {
	instruction = {
		event_id: 9007199254740999.I64,
		event_key: "00000000-0000-4000-8000-000000000099",
		created_at: "stamp\"\\\n",
		version: 1.I64,
		data: "{\"kind\":\"InstructionReceived\",\"payload\":{\"session_id\":\"91929394-9596-4fab-bfcd-aabbccddeeff\",\"source\":9007199254740993,\"content\":\"go\"}}",
	}
	(fetching, get) = HttpClient.update(HttpClient.init(9007199254740993), Sync)
	Replay.get([instruction], get).map_ok(
		|exchange| {
			(applying, effect) = HttpClient.update(fetching, exchange.action)
			page = {
				cursor: 9007199254740999,
				has_more: False,
				events: [{ event_id: 9007199254740999, event_key: Some("00000000-0000-4000-8000-000000000099"), created_at: Some("stamp\"\\\n"), version: 1, event: InstructionReceived({ session_id: worker, source: 9007199254740993, content: "go", client_message_id: None }) }],
				changes: [{ event_id: 9007199254740999, session_id: worker, kind: Instruction({ content: "go", source_event_id: 9007199254740993, client_message_id: None }) }],
			}
			(still_applying, duplicate) = HttpClient.update(applying, exchange.action)
			(committed, ack) = HttpClient.update(still_applying, ApplyResult(exchange.id, True))
			(next, next_get) = HttpClient.update(committed, Sync)
			(still_fetching, stale) = HttpClient.update(next, exchange.action)
			tail = Replay.get([instruction], next_get).map_ok(
				|empty| {
					(_, tail_effect) = HttpClient.update(still_fetching, empty.action)
					tail_effect
				},
			)
			(exchange.body, effect == Apply(exchange.id, page), duplicate, ack, stale, tail)
		},
	)
}

expect wire_round_trip == Ok((wire_golden, True, None, Synced(9007199254740999), None, Ok(Synced(9007199254740999))))

# A valid preceding row does not make an invalid stored row partially applicable.
bad_page_recovery = {
	good = row(9007199254740999, "00000000-0000-4000-8000-000000000099", "SessionDeleted", "{\"session_id\":\"${worker}\"}")
	bad = row(9007199254741002, "00000000-0000-4000-8000-000000000102", "UserReceived", "{\"session_id\":\"router\"}")
	unsupported = { ..row(9007199254741002, bad.event_key, "SessionDeleted", "{\"session_id\":\"${worker}\"}"), version: 2 }
	(fetching, get) = HttpClient.update(HttpClient.init(9007199254740993), Sync)
	[bad, unsupported].map(
		|invalid| {
			Replay.get([good, invalid], get).map_ok(
				|exchange| {
					(failed, effect) = HttpClient.update(fetching, exchange.action)
					(retry, retry_get) = HttpClient.update(failed, Sync)
					recovered = Replay.get([good], retry_get).map_ok(
						|next| {
							(_, apply) = HttpClient.update(retry, next.action)
							recovered_page = match apply {
								Apply(id, { cursor: 9007199254740999, has_more: False, changes, .. }) =>
									id == next.id and changes == [{ event_id: 9007199254740999, session_id: worker, kind: Delete }]
								_ => False
							}
							(next.after, next.id != exchange.id, recovered_page)
						},
					)
					(effect, HttpClient.cursor(failed), recovered)
				},
			)
		},
	)
}

bad_page_expected = Ok((Failed(InvalidPage), 9007199254740993, Ok((9007199254740993, True, True))))
expect bad_page_recovery == [bad_page_expected, bad_page_expected]
