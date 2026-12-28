import events.Sync

Conformance := []

uuid = "01234567-89ab-4cde-8f01-23456789abcd"

worker = "91929394-9596-4fab-bfcd-aabbccddeeff"

send : Str, Sync.Optional(Str), Sync.Optional(Str) -> Sync.Action
send = |message, session_id, client_message_id| Send({ message, session_id, client_message_id })

request_id : Sync.Optional(Sync.Effect) -> U64
request_id = |effect| match effect {
	Some(Get(id, _)) | Some(Post(id, _, _)) => id
	_ => 0
}

post_body : Sync.Optional(Sync.Effect) -> Try(Dict(Str, Str), [NotAPost])
post_body = |effect| match effect {
	Some(Post(_, "/message", body)) => Json.parse(body).map_err(|_| NotAPost)
	_ => Err(NotAPost)
}

reply : U64, U16, List(U8) -> Sync.Action
reply = |id, status, body| HttpResult(id, Response({ status, body }))

event : I64, Str, Str -> Str
event = |id, kind, payload| "{\"event_id\":\"${id.to_str()}\",\"version\":1,\"created_at\":\"stamp\",\"data\":{\"kind\":\"${kind}\",\"payload\":${payload}}}"

page : U64, List(Str), Bool -> Sync.Action
page = |id, rows, more| reply(id, 200, "{\"has_more\":${Json.to_str(more)},\"items\":[${Str.join_with(rows, ",")}]}".to_utf8())

apply : U64, I64, Bool, List(Sync.Change) -> Sync.Optional(Sync.Effect)
apply = |id, cursor, has_more, changes| Some(Apply(id, { cursor, has_more, changes }))

# A routed echo can be committed while its POST is still in flight.
expect {
	action = send("hello", Some("router"), Some(uuid.with_ascii_uppercased()))
	(fetching, get) = Sync.update(Sync.init(0), Sync)
	(both, post) = Sync.update(fetching, action)
	get_id = request_id(get)
	post_id = request_id(post)
	(too_early, premature) = Sync.update(both, ApplyResult(get_id, True))
	(fetch_busy, busy_fetch) = Sync.update(too_early, Sync)
	(send_busy, busy_send) = Sync.update(fetch_busy, action)
	echo = event(4, "UserReceived", "{\"session_id\":\"router\",\"content\":\"hello\",\"client_message_id\":\"${uuid}\"}")
	response = page(get_id, [echo], True)
	(applying, batch) = Sync.update(send_busy, response)
	(wrong, wrong_apply) = Sync.update(applying, ApplyResult(post_id, True))
	(duplicate, duplicate_http) = Sync.update(wrong, response)
	(continued, next) = Sync.update(duplicate, ApplyResult(get_id, True))
	next_id = request_id(next)
	(old_http, stale_http) = Sync.update(continued, page(get_id, [], False))
	(old_apply, stale_apply) = Sync.update(old_http, ApplyResult(get_id, True))
	(failed, disconnected) = Sync.update(old_apply, HttpResult(next_id, TransportFailure))
	(still_sending, busy_after_failure) = Sync.update(failed, action)
	(done, sent) = Sync.update(still_sending, reply(post_id, 204, [255]))
	(_, duplicate_post) = Sync.update(done, HttpResult(post_id, TransportFailure))

	changes = [{ event_id: 4, session_id: "router", kind: User({ content: "hello", client_message_id: Some(uuid), destination_session_id: None }) }]
	[
		get == Some(Get(get_id, "/events?after=0")),
		post_body(post) == Ok(Dict.from_list([("message", "hello"), ("client_message_id", uuid)])),
		post_id != get_id,
		premature == None,
		busy_fetch == Some(Failed(Busy)) and busy_send == Some(Failed(Busy)),
		batch == apply(get_id, 4, True, changes),
		Sync.cursor(duplicate) == 0,
		wrong_apply == None and duplicate_http == None and stale_http == None and stale_apply == None,
		next == Some(Get(next_id, "/events?after=4")),
		next_id != get_id and next_id != post_id,
		disconnected == Some(Failed(TransportFailure)),
		busy_after_failure == Some(Failed(Busy)),
		sent == Some(Sent) and duplicate_post == None,
		Sync.cursor(done) == 4,
	].all(|ok| ok)
}

# The order can reverse: POST first, then both linked direct-delivery changes.
expect {
	source = 9007199254740993.I64
	(sending, post) = Sync.update(Sync.init(source - 1), send("continue", Some(worker), Some(uuid)))
	(overlap, get) = Sync.update(sending, Sync)
	post_id = request_id(post)
	get_id = request_id(get)
	(fetching, sent) = Sync.update(overlap, reply(post_id, 299, []))
	(stale, late_failure) = Sync.update(fetching, HttpResult(post_id, TransportFailure))
	rows = [
		event(source, "DirectSubmitted", "{\"session_id\":\"router\",\"to\":${Json.to_str(worker)},\"content\":\"continue\",\"client_message_id\":\"${uuid}\"}"),
		event(source + 1, "InstructionReceived", "{\"session_id\":${Json.to_str(worker)},\"source\":${source.to_str()},\"content\":\"continue\",\"client_message_id\":\"${uuid}\"}"),
		event(source + 2, "DirectSubmitted", "{\"session_id\":\"router\",\"to\":${Json.to_str(worker)},\"content\":\"legacy\"}"),
		event(source + 3, "InstructionReceived", "{\"session_id\":${Json.to_str(worker)},\"source\":${(source + 2).to_str()},\"content\":\"legacy\"}"),
	]
	(applying, batch) = Sync.update(stale, page(get_id, rows, False))
	(done, synced) = Sync.update(applying, ApplyResult(get_id, True))

	changes = [
		{ event_id: source, session_id: "router", kind: User({ content: "continue", client_message_id: Some(uuid), destination_session_id: Some(worker) }) },
		{ event_id: source + 1, session_id: worker, kind: Instruction({ content: "continue", client_message_id: Some(uuid), source_event_id: source }) },
		{ event_id: source + 2, session_id: "router", kind: User({ content: "legacy", client_message_id: None, destination_session_id: Some(worker) }) },
		{ event_id: source + 3, session_id: worker, kind: Instruction({ content: "legacy", client_message_id: None, source_event_id: source + 2 }) },
	]
	[
		post_body(post) == Ok(Dict.from_list([("message", "continue"), ("session_id", worker), ("client_message_id", uuid)])),
		get == Some(Get(get_id, "/events?after=9007199254740992")) and get_id != post_id,
		sent == Some(Sent) and late_failure == None,
		Sync.cursor(stale) == source - 1,
		batch == apply(get_id, source + 3, False, changes),
		synced == Some(Synced(source + 3)) and Sync.cursor(done) == source + 3,
	].all(|ok| ok)
}

# Exercise escaping separately with a synthetic target that the server would not issue.
expect {
	text = "uncertain \"delivery\"\n💬"
	target = "worker\\id"
	(_, post) = Sync.update(Sync.init(0), send(text, Some(target), Some(uuid)))
	post_body(post) == Ok(Dict.from_list([("message", text), ("session_id", target), ("client_message_id", uuid)]))
}

# Internal-only pages also need acknowledgement; a failed apply is replayable.
expect {
	max = 9223372036854775807.I64
	(first, get) = Sync.update(Sync.init(0), Sync)
	id = request_id(get)
	deleted = event(2, "SessionDeleted", "{\"session_id\":\"${worker}\"}")
	(applying, batch) = Sync.update(first, page(id, [deleted], True))
	(next, next_get) = Sync.update(applying, ApplyResult(id, True))
	next_id = request_id(next_get)
	internal = event(max, "TurnStarted", "{\"session_id\":\"router\",\"input_id\":2}")
	(pending, internal_batch) = Sync.update(next, page(next_id, [internal], True))
	(busy, busy_fetch) = Sync.update(pending, Sync)
	(failed, failure) = Sync.update(busy, ApplyResult(next_id, False))
	(retry, retry_get) = Sync.update(failed, Sync)
	retry_id = request_id(retry_get)
	(stale, stale_ack) = Sync.update(retry, ApplyResult(next_id, True))
	(reapplying, replay) = Sync.update(stale, page(retry_id, [internal], True))
	(caught_up, final_get) = Sync.update(reapplying, ApplyResult(retry_id, True))
	final_id = request_id(final_get)
	(done, empty) = Sync.update(caught_up, page(final_id, [], False))

	[
		get == Some(Get(id, "/events?after=0")),
		batch == apply(id, 2, True, [{ event_id: 2, session_id: worker, kind: Delete }]),
		next_get == Some(Get(next_id, "/events?after=2")),
		internal_batch == apply(next_id, max, True, []) and Sync.cursor(pending) == 2,
		busy_fetch == Some(Failed(Busy)),
		failure == Some(Failed(ApplyFailure)) and Sync.cursor(failed) == 2,
		retry_get == Some(Get(retry_id, "/events?after=2")) and retry_id != next_id,
		stale_ack == None,
		replay == apply(retry_id, max, True, []) and Sync.cursor(caught_up) == max,
		final_get == Some(Get(final_id, "/events?after=9223372036854775807")),
		empty == Some(Synced(max)) and Sync.cursor(done) == max,
	].all(|ok| ok)
}

# Failed GETs release the fetch slot without moving the saved cursor.
expect {
	(declined, first) = Sync.update(Sync.init(2), Sync)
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
			(failed, failure) = Sync.update(declined, response)
			(retry, get) = Sync.update(failed, Sync)
			retry_id = request_id(get)
			(done, synced) = Sync.update(retry, page(retry_id, [], False))
			[
				failure == Some(Failed(error)) and Sync.cursor(failed) == 2,
				get == Some(Get(retry_id, "/events?after=2")) and retry_id != id,
				synced == Some(Synced(2)) and Sync.cursor(done) == 2,
			].all(|ok| ok)
		},
	)
	first == Some(Get(id, "/events?after=2")) and recovered
}

# Ambiguous delivery is not retried automatically, but its echo still reconciles.
expect {
	text = "uncertain delivery"
	action = send(text, None, Some(uuid))
	(sending, post) = Sync.update(Sync.init(0), action)
	(both, fetch) = Sync.update(sending, Sync)
	post_id = request_id(post)
	get_id = request_id(fetch)
	(fetching, lost) = Sync.update(both, HttpResult(post_id, TransportFailure))
	echo = event(2, "UserReceived", "{\"session_id\":\"router\",\"content\":${Json.to_str(text)},\"client_message_id\":\"${uuid}\"}")
	(applying, batch) = Sync.update(fetching, page(get_id, [echo], False))
	(retried, retry) = Sync.update(applying, action)
	retry_id = request_id(retry)
	(stale, late_success) = Sync.update(retried, reply(post_id, 204, []))
	(delivered, retry_sent) = Sync.update(stale, reply(retry_id, 204, []))
	(_, delivered_synced) = Sync.update(delivered, ApplyResult(get_id, True))
	(conflicted, conflict) = Sync.update(stale, reply(retry_id, 409, []))
	(done, synced) = Sync.update(conflicted, ApplyResult(get_id, True))
	(_, fresh) = Sync.update(done, send("another message", None, None))

	changes = [{ event_id: 2, session_id: "router", kind: User({ content: text, client_message_id: Some(uuid), destination_session_id: None }) }]
	same_post = match post {
		Some(Post(_, path, body)) => retry == Some(Post(retry_id, path, body))
		_ => False
	}
	[
		post_body(post) == Ok(Dict.from_list([("message", text), ("client_message_id", uuid)])),
		fetch == Some(Get(get_id, "/events?after=0")),
		lost == Some(Failed(TransportFailure)),
		batch == apply(get_id, 2, False, changes),
		same_post and retry_id != post_id,
		late_success == None and retry_sent == Some(Sent),
		delivered_synced == Some(Synced(2)),
		conflict == Some(Failed(HttpStatus(409))),
		synced == Some(Synced(2)) and Sync.cursor(done) == 2,
		post_body(fresh) == Ok(Dict.single("message", "another message")),
	].all(|ok| ok)
}

expect {
	base = Sync.init(0)
	(left, left_get) = Sync.update(base, Sync)
	(right, right_get) = Sync.update(base, Sync)
	id = request_id(left_get)
	(pending, _) = Sync.update(left, page(id, [event(1, "SessionDeleted", "{\"session_id\":\"${worker}\"}")], False))
	(committed, advanced) = Sync.update(pending, ApplyResult(id, True))
	(unchanged, caught_up) = Sync.update(right, page(id, [], False))
	(_, left_next) = Sync.update(committed, Sync)
	(_, right_next) = Sync.update(unchanged, Sync)
	next_id = request_id(left_next)
	[
		left_get == Some(Get(id, "/events?after=0")) and right_get == left_get,
		advanced == Some(Synced(1)) and caught_up == Some(Synced(0)),
		Sync.cursor(committed) == 1 and Sync.cursor(unchanged) == 0,
		left_next == Some(Get(next_id, "/events?after=1")),
		right_next == Some(Get(next_id, "/events?after=0")) and next_id != id,
	].all(|ok| ok)
}

expect {
	(fetching, get) = Sync.update(Sync.init(0), Sync)
	id = request_id(get)
	assistant = |number, content, phase| event(number, "AssistantMessage", "{\"session_id\":\"${worker}\",\"turn_id\":1,\"parent_id\":${(number - 1).to_str()},\"content\":${Json.to_str(content)},\"phase\":\"${phase}\"}")
	rows = [
		event(1, "InitialMetadata", "{\"session_id\":\"${worker}\",\"title\":\"Trip\",\"summary\":\"Plan a hike\"}"),
		assistant(2, "Checking…", "Commentary"),
		assistant(3, "Done", "FinalAnswer"),
		assistant(4, "Next", "Unspecified"),
		event(5, "TurnFailed", "{\"session_id\":\"${worker}\",\"turn_id\":1,\"parent_id\":4,\"input_id\":1,\"detail\":\"Provider offline\"}"),
	]
	(applying, batch) = Sync.update(fetching, page(id, rows, False))
	(_, synced) = Sync.update(applying, ApplyResult(id, True))
	changes = [
		{ event_id: 1, session_id: worker, kind: Title({ title: "Trip", summary: "Plan a hike" }) },
		{ event_id: 2, session_id: worker, kind: Assistant({ content: "Checking…", phase: Commentary }) },
		{ event_id: 3, session_id: worker, kind: Assistant({ content: "Done", phase: FinalAnswer }) },
		{ event_id: 4, session_id: worker, kind: Assistant({ content: "Next", phase: Unspecified }) },
		{ event_id: 5, session_id: worker, kind: TurnFailed("Provider offline") },
	]
	get == Some(Get(id, "/events?after=0")) and batch == apply(id, 5, False, changes) and synced == Some(Synced(5))
}

# Validation failures must not occupy the send slot.
expect {
	["", " \t\r\n", "  　"].all(
		|blank| {
			(no_target, bad_target) = Sync.update(Sync.init(0), send("hello", Some(blank), None))
			(no_text, bad_text) = Sync.update(no_target, send(blank, Some(worker), None))
			(_, routed) = Sync.update(no_text, send(blank, Some("router"), Some(uuid)))
			bad_target == Some(Failed(InvalidSubmission)) and bad_text == Some(Failed(InvalidSubmission)) and
				post_body(routed) == Ok(Dict.from_list([("message", blank), ("client_message_id", uuid)]))
		},
	)
}
