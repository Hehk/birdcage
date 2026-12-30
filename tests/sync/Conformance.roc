import http.HttpClient

Conformance := []

uuid = "01234567-89ab-4cde-8f01-23456789abcd"

worker = "91929394-9596-4fab-bfcd-aabbccddeeff"

send : Str, HttpClient.Optional(Str), HttpClient.Optional(Str) -> HttpClient.Action
send = |message, session_id, client_message_id| Send({ message, session_id, client_message_id })

request_id : HttpClient.Effect -> U64
request_id = |effect| match effect {
	Get(id, _) | Post(id, _, _) => id
	_ => 0
}

post_body : HttpClient.Effect -> Try(Dict(Str, Str), [NotAPost])
post_body = |effect| match effect {
	Post(_, "/message", body) => Json.parse(body).map_err(|_| NotAPost)
	_ => Err(NotAPost)
}

reply : U64, U16, List(U8) -> HttpClient.Action
reply = |id, status, body| HttpResult(id, Response({ status, body }))

event : I64, Str, Str -> Str
event = |id, kind, payload| "{\"event_id\":\"${id.to_str()}\",\"version\":1,\"created_at\":\"stamp\",\"data\":{\"kind\":\"${kind}\",\"payload\":${payload}}}"

page : U64, List(Str), Bool -> HttpClient.Action
page = |id, rows, more| reply(id, 200, "{\"has_more\":${Json.to_str(more)},\"items\":[${Str.join_with(rows, ",")}]}".to_utf8())

applied : HttpClient.Effect, U64, I64, Bool, List(HttpClient.Change) -> Bool
applied = |effect, id, cursor, has_more, changes| match effect {
	Apply(request, batch) => (request, batch.cursor, batch.has_more, batch.changes) == (id, cursor, has_more, changes)
	_ => False
}

# A routed echo can be committed while its POST is still in flight.
expect {
	action = send("hello", Some("router"), Some(uuid.with_ascii_uppercased()))
	(fetching, get) = HttpClient.update(HttpClient.init(0), Sync)
	(both, post) = HttpClient.update(fetching, action)
	get_id = request_id(get)
	post_id = request_id(post)
	(too_early, premature) = HttpClient.update(both, ApplyResult(get_id, True))
	(fetch_busy, busy_fetch) = HttpClient.update(too_early, Sync)
	(send_busy, busy_send) = HttpClient.update(fetch_busy, action)
	echo = event(4, "UserReceived", "{\"session_id\":\"router\",\"content\":\"hello\",\"client_message_id\":\"${uuid}\"}")
	response = page(get_id, [echo], True)
	(applying, batch) = HttpClient.update(send_busy, response)
	(wrong, wrong_apply) = HttpClient.update(applying, ApplyResult(post_id, True))
	(duplicate, duplicate_http) = HttpClient.update(wrong, response)
	(continued, next) = HttpClient.update(duplicate, ApplyResult(get_id, True))
	next_id = request_id(next)
	(old_http, stale_http) = HttpClient.update(continued, page(get_id, [], False))
	(old_apply, stale_apply) = HttpClient.update(old_http, ApplyResult(get_id, True))
	(failed, disconnected) = HttpClient.update(old_apply, HttpResult(next_id, TransportFailure))
	(still_sending, busy_after_failure) = HttpClient.update(failed, action)
	(done, sent) = HttpClient.update(still_sending, reply(post_id, 204, [255]))
	(_, duplicate_post) = HttpClient.update(done, HttpResult(post_id, TransportFailure))

	changes = [{ event_id: 4, session_id: "router", kind: User({ content: "hello", client_message_id: Some(uuid), destination_session_id: None }) }]
	[
		get == Get(get_id, "/events?after=0"),
		post_body(post) == Ok(Dict.from_list([("message", "hello"), ("client_message_id", uuid)])),
		post_id != get_id,
		premature == None,
		busy_fetch == Failed(Busy) and busy_send == Failed(Busy),
		applied(batch, get_id, 4, True, changes),
		HttpClient.cursor(duplicate) == 0,
		wrong_apply == None and duplicate_http == None and stale_http == None and stale_apply == None,
		next == Get(next_id, "/events?after=4"),
		next_id != get_id and next_id != post_id,
		disconnected == Failed(TransportFailure),
		busy_after_failure == Failed(Busy),
		sent == Sent and duplicate_post == None,
		HttpClient.cursor(done) == 4,
	].all(|ok| ok)
}

# The order can reverse: POST first, then both linked direct-delivery changes.
expect {
	source = 9007199254740993.I64
	(sending, post) = HttpClient.update(HttpClient.init(source - 1), send("continue", Some(worker), Some(uuid)))
	(overlap, get) = HttpClient.update(sending, Sync)
	post_id = request_id(post)
	get_id = request_id(get)
	(fetching, sent) = HttpClient.update(overlap, reply(post_id, 299, []))
	(stale, late_failure) = HttpClient.update(fetching, HttpResult(post_id, TransportFailure))
	rows = [
		event(source, "DirectSubmitted", "{\"session_id\":\"router\",\"to\":${Json.to_str(worker)},\"content\":\"continue\",\"client_message_id\":\"${uuid}\"}"),
		event(source + 1, "InstructionReceived", "{\"session_id\":${Json.to_str(worker)},\"source\":${source.to_str()},\"content\":\"continue\",\"client_message_id\":\"${uuid}\"}"),
		event(source + 2, "DirectSubmitted", "{\"session_id\":\"router\",\"to\":${Json.to_str(worker)},\"content\":\"legacy\"}"),
		event(source + 3, "InstructionReceived", "{\"session_id\":${Json.to_str(worker)},\"source\":${(source + 2).to_str()},\"content\":\"legacy\"}"),
	]
	(applying, batch) = HttpClient.update(stale, page(get_id, rows, False))
	(done, synced) = HttpClient.update(applying, ApplyResult(get_id, True))

	changes = [
		{ event_id: source, session_id: "router", kind: User({ content: "continue", client_message_id: Some(uuid), destination_session_id: Some(worker) }) },
		{ event_id: source + 1, session_id: worker, kind: Instruction({ content: "continue", client_message_id: Some(uuid), source_event_id: source }) },
		{ event_id: source + 2, session_id: "router", kind: User({ content: "legacy", client_message_id: None, destination_session_id: Some(worker) }) },
		{ event_id: source + 3, session_id: worker, kind: Instruction({ content: "legacy", client_message_id: None, source_event_id: source + 2 }) },
	]
	[
		post_body(post) == Ok(Dict.from_list([("message", "continue"), ("session_id", worker), ("client_message_id", uuid)])),
		get == Get(get_id, "/events?after=9007199254740992") and get_id != post_id,
		sent == Sent and late_failure == None,
		HttpClient.cursor(stale) == source - 1,
		applied(batch, get_id, source + 3, False, changes),
		synced == Synced(source + 3) and HttpClient.cursor(done) == source + 3,
	].all(|ok| ok)
}

# Exercise escaping separately with a synthetic target that the server would not issue.
expect {
	text = "uncertain \"delivery\"\n💬"
	target = "worker\\id"
	(_, post) = HttpClient.update(HttpClient.init(0), send(text, Some(target), Some(uuid)))
	post_body(post) == Ok(Dict.from_list([("message", text), ("session_id", target), ("client_message_id", uuid)]))
}

# Internal-only pages also need acknowledgement; a failed apply is replayable.
expect {
	max = 9223372036854775807.I64
	(first, get) = HttpClient.update(HttpClient.init(0), Sync)
	id = request_id(get)
	deleted = event(2, "SessionDeleted", "{\"session_id\":\"${worker}\"}")
	(applying, batch) = HttpClient.update(first, page(id, [deleted], True))
	(next, next_get) = HttpClient.update(applying, ApplyResult(id, True))
	next_id = request_id(next_get)
	internal = event(max, "TurnStarted", "{\"session_id\":\"router\",\"input_id\":2}")
	(pending, internal_batch) = HttpClient.update(next, page(next_id, [internal], True))
	(busy, busy_fetch) = HttpClient.update(pending, Sync)
	(failed, failure) = HttpClient.update(busy, ApplyResult(next_id, False))
	(retry, retry_get) = HttpClient.update(failed, Sync)
	retry_id = request_id(retry_get)
	(stale, stale_ack) = HttpClient.update(retry, ApplyResult(next_id, True))
	(reapplying, replay) = HttpClient.update(stale, page(retry_id, [internal], True))
	(caught_up, final_get) = HttpClient.update(reapplying, ApplyResult(retry_id, True))
	final_id = request_id(final_get)
	(done, empty) = HttpClient.update(caught_up, page(final_id, [], False))
	internal_page : HttpClient.Page
	internal_page = { cursor: max, has_more: True, events: [{ event_id: max, event_key: None, created_at: Some("stamp"), version: 1, event: TurnStarted({ session_id: "router", input_id: 2 }) }], changes: [] }

	[
		get == Get(id, "/events?after=0"),
		applied(batch, id, 2, True, [{ event_id: 2, session_id: worker, kind: Delete }]),
		next_get == Get(next_id, "/events?after=2"),
		internal_batch == Apply(next_id, internal_page) and HttpClient.cursor(pending) == 2,
		busy_fetch == Failed(Busy),
		failure == Failed(ApplyFailure) and HttpClient.cursor(failed) == 2,
		retry_get == Get(retry_id, "/events?after=2") and retry_id != next_id,
		stale_ack == None,
		replay == Apply(retry_id, internal_page) and HttpClient.cursor(caught_up) == max,
		final_get == Get(final_id, "/events?after=9223372036854775807"),
		empty == Synced(max) and HttpClient.cursor(done) == max,
	].all(|ok| ok)
}

# Failed GETs release the fetch slot without moving the saved cursor.
expect {
	(declined, first) = HttpClient.update(HttpClient.init(2), Sync)
	id = request_id(first)
	invalid_utf8 = "{\"has_more\":false,\"items\":[],\"ignored\":\"".to_utf8().append(255).concat("\"}".to_utf8())
	failures = [
		(HttpResult(id, TransportFailure), TransportFailure),
		(reply(id, 403, [255]), HttpStatus(403)),
		(reply(id, 200, "not JSON".to_utf8()), InvalidPage),
		(reply(id, 200, invalid_utf8), InvalidPage),
		(page(id, [], True), InvalidPage),
		(page(id, [event(2, "SessionDeleted", "{\"session_id\":\"${worker}\"}")], False), InvalidPage),
	]
	recovered = failures.all(
		|(response, error)| {
			(failed, failure) = HttpClient.update(declined, response)
			(retry, get) = HttpClient.update(failed, Sync)
			retry_id = request_id(get)
			(done, synced) = HttpClient.update(retry, page(retry_id, [], False))
			[
				failure == Failed(error) and HttpClient.cursor(failed) == 2,
				get == Get(retry_id, "/events?after=2") and retry_id != id,
				synced == Synced(2) and HttpClient.cursor(done) == 2,
			].all(|ok| ok)
		},
	)
	first == Get(id, "/events?after=2") and recovered
}

# A legacy row's payload UUID is not a substitute for a missing event key.
expect {
	(fetching, get) = HttpClient.update(HttpClient.init(0), Sync)
	id = request_id(get)
	legacy = event(1, "UserReceived", "{\"session_id\":\"router\",\"content\":\"legacy\",\"client_message_id\":\"01234567-89ab-4cde-8f01-23456789abcd\"}")
	(_, legacy_apply) = HttpClient.update(fetching, page(id, [legacy], False))
	entries = [{ event_id: 1, event_key: None, created_at: Some("stamp"), version: 1, event: UserReceived({ session_id: "router", content: "legacy", client_message_id: Some(uuid) }) }]
	changes = [{ event_id: 1, session_id: "router", kind: User({ content: "legacy", client_message_id: Some(uuid), destination_session_id: None }) }]
	legacy_apply == Apply(id, { cursor: 1, has_more: False, events: entries, changes })
}

expect {
	(fetching, get) = HttpClient.update(HttpClient.init(0), Sync)
	id = request_id(get)
	["null", "42", "false", "[]", "{}", "\"\"", "\"not-a-uuid\"", "\"01234567-89AB-4CDE-8F01-23456789ABCD\""].all(
		|key| {
			row = "{\"event_id\":\"1\",\"event_key\":${key},\"version\":1,\"data\":{\"kind\":\"SessionDeleted\",\"payload\":{\"session_id\":\"router\"}}}"
			(state, effect) = HttpClient.update(fetching, page(id, [row], False))
			effect == Failed(InvalidPage) and HttpClient.cursor(state) == 0
		},
	)
}

# Ambiguous delivery is not retried automatically, but its echo still reconciles.
expect {
	text = "uncertain delivery"
	action = send(text, None, Some(uuid))
	(sending, post) = HttpClient.update(HttpClient.init(0), action)
	(both, fetch) = HttpClient.update(sending, Sync)
	post_id = request_id(post)
	get_id = request_id(fetch)
	(fetching, lost) = HttpClient.update(both, HttpResult(post_id, TransportFailure))
	echo = event(2, "UserReceived", "{\"session_id\":\"router\",\"content\":${Json.to_str(text)},\"client_message_id\":\"${uuid}\"}")
	(applying, batch) = HttpClient.update(fetching, page(get_id, [echo], False))
	(retried, retry) = HttpClient.update(applying, action)
	retry_id = request_id(retry)
	(stale, late_success) = HttpClient.update(retried, reply(post_id, 204, []))
	(delivered, retry_sent) = HttpClient.update(stale, reply(retry_id, 204, []))
	(_, delivered_synced) = HttpClient.update(delivered, ApplyResult(get_id, True))
	(conflicted, conflict) = HttpClient.update(stale, reply(retry_id, 409, []))
	(done, synced) = HttpClient.update(conflicted, ApplyResult(get_id, True))
	(_, fresh) = HttpClient.update(done, send("another message", None, None))

	changes = [{ event_id: 2, session_id: "router", kind: User({ content: text, client_message_id: Some(uuid), destination_session_id: None }) }]
	same_post = match post {
		Post(_, path, body) => retry == Post(retry_id, path, body)
		_ => False
	}
	[
		post_body(post) == Ok(Dict.from_list([("message", text), ("client_message_id", uuid)])),
		fetch == Get(get_id, "/events?after=0"),
		lost == Failed(TransportFailure),
		applied(batch, get_id, 2, False, changes),
		same_post and retry_id != post_id,
		late_success == None and retry_sent == Sent,
		delivered_synced == Synced(2),
		conflict == Failed(HttpStatus(409)),
		synced == Synced(2) and HttpClient.cursor(done) == 2,
		post_body(fresh) == Ok(Dict.single("message", "another message")),
	].all(|ok| ok)
}

expect {
	base = HttpClient.init(0)
	(left, left_get) = HttpClient.update(base, Sync)
	(right, right_get) = HttpClient.update(base, Sync)
	id = request_id(left_get)
	(pending, _) = HttpClient.update(left, page(id, [event(1, "SessionDeleted", "{\"session_id\":\"${worker}\"}")], False))
	(committed, advanced) = HttpClient.update(pending, ApplyResult(id, True))
	(unchanged, caught_up) = HttpClient.update(right, page(id, [], False))
	(_, left_next) = HttpClient.update(committed, Sync)
	(_, right_next) = HttpClient.update(unchanged, Sync)
	next_id = request_id(left_next)
	[
		left_get == Get(id, "/events?after=0") and right_get == left_get,
		advanced == Synced(1) and caught_up == Synced(0),
		HttpClient.cursor(committed) == 1 and HttpClient.cursor(unchanged) == 0,
		left_next == Get(next_id, "/events?after=1"),
		right_next == Get(next_id, "/events?after=0") and next_id != id,
	].all(|ok| ok)
}

expect {
	(fetching, get) = HttpClient.update(HttpClient.init(0), Sync)
	id = request_id(get)
	assistant = |number, content, phase| event(number, "AssistantMessage", "{\"session_id\":\"${worker}\",\"turn_id\":1,\"parent_id\":${(number - 1).to_str()},\"content\":${Json.to_str(content)},\"phase\":\"${phase}\"}")
	rows = [
		event(1, "InitialMetadata", "{\"session_id\":\"${worker}\",\"title\":\"Trip\",\"summary\":\"Plan a hike\"}"),
		assistant(2, "Checking…", "Commentary"),
		assistant(3, "Done", "FinalAnswer"),
		assistant(4, "Next", "Unspecified"),
		event(5, "TurnFailed", "{\"session_id\":\"${worker}\",\"turn_id\":1,\"parent_id\":4,\"input_id\":1,\"detail\":\"Provider offline\"}"),
	]
	(applying, batch) = HttpClient.update(fetching, page(id, rows, False))
	(_, synced) = HttpClient.update(applying, ApplyResult(id, True))
	changes = [
		{ event_id: 1, session_id: worker, kind: Title({ title: "Trip", summary: "Plan a hike" }) },
		{ event_id: 2, session_id: worker, kind: Assistant({ content: "Checking…", phase: Commentary }) },
		{ event_id: 3, session_id: worker, kind: Assistant({ content: "Done", phase: FinalAnswer }) },
		{ event_id: 4, session_id: worker, kind: Assistant({ content: "Next", phase: Unspecified }) },
		{ event_id: 5, session_id: worker, kind: TurnFailed("Provider offline") },
	]
	get == Get(id, "/events?after=0") and applied(batch, id, 5, False, changes) and synced == Synced(5)
}

# Validation failures must not occupy the send slot.
expect {
	["", " \t\r\n", "  　"].all(
		|blank| {
			(no_target, bad_target) = HttpClient.update(HttpClient.init(0), send("hello", Some(blank), None))
			(no_text, bad_text) = HttpClient.update(no_target, send(blank, Some(worker), None))
			(_, routed) = HttpClient.update(no_text, send(blank, Some("router"), Some(uuid)))
			bad_target == Failed(InvalidSubmission) and bad_text == Failed(InvalidSubmission) and
				post_body(routed) == Ok(Dict.from_list([("message", blank), ("client_message_id", uuid)]))
		},
	)
}
