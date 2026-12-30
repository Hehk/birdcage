import events.Conversation
import events.SessionEvent
import events.Sync
import uuid.Uuid

HttpClient := {
	sync : Sync,
	request_id : U64,
	# HTTP IDs also count POSTs; the reducer's IDs count only fetches.
	feed_request : Optional({ http : U64, feed : U64 }),
	send_id : Optional(U64),
}.{
	Optional(a) : SessionEvent.Option(a)

	## Reuse a client message UUID only for an explicit retry of the same text and target.
	Submission : { message : Str, session_id : Optional(Str), client_message_id : Optional(Str) }
	HttpResult : [TransportFailure, Response({ status : U16, body : List(U8) })]
	Action : [Sync, Send(Submission), HttpResult(U64, HttpResult), ApplyResult(U64, Bool)]
	Failure : [Busy, InvalidSubmission, InvalidPage, TransportFailure, ApplyFailure, HttpStatus(U16)]

	## Sent means HTTP acceptance, not a reply. Only sends with a UUID await durable storage.
	Effect : [None, Get(U64, Str), Post(U64, Str, Str), Apply(U64, Page), Synced(I64), Sent, Failed(Failure)]
	Entry : Sync.Entry
	Page : { cursor : I64, has_more : Bool, events : List(Entry), changes : List(Change) }

	## Identify events by event_id within a server history. Use UUIDs to reconcile sends within a session.
	Change : { event_id : I64, session_id : Str, kind : Kind }
	Kind : [
		Router(Optional(Str)),
		Worker(Optional(Str)),
		Title({ title : Str, summary : Str }),
		Rename(Optional(Str)),
		Delete,
		User({ content : Str, client_message_id : Optional(Str), destination_session_id : Optional(Str) }),
		Instruction({ content : Str, client_message_id : Optional(Str), source_event_id : I64 }),
		Assistant({ content : Str, phase : Conversation.Phase }),
		TurnFailed(Str),
	]

	## Use the stored cursor for this server history, or zero. Discard callbacks from before init.
	init : I64 -> HttpClient
	init = |cursor| HttpClient.{ sync: Sync.init(cursor), request_id: 0, feed_request: None, send_id: None }

	cursor : HttpClient -> I64
	cursor = |state| Sync.cursor(state.sync)

	## One GET/apply chain and one POST can overlap. Run effects externally; do not automatically retry POST.
	## Persist the page and proposed cursor atomically before reporting ApplyResult(id, True).
	update : HttpClient, Action -> (HttpClient, Effect)
	update = |state, action| match action {
		Sync => advance(state, Sync)
		Send(submission) => match state.send_id {
			Some(_) => (state, Failed(Busy))
			None => match message_body(submission) {
				Err(InvalidSubmission) => (state, Failed(InvalidSubmission))
				Ok(body) => {
					id = state.request_id + 1
					({ ..state, request_id: id, send_id: Some(id) }, Post(id, "/message", body))
				}
			}
		}
		HttpResult(id, result) => {
			if state.send_id == Some(id) {
				effect = match response_body(result) {
					Ok(_) => Sent
					Err(TransportFailure) => Failed(TransportFailure)
					Err(HttpStatus(status)) => Failed(HttpStatus(status))
				}
				return ({ ..state, send_id: None }, effect)
			}
			match state.feed_request {
				Some(request) if request.http == id and Sync.awaiting_batch(state.sync, request.feed) => receive(state, request, result)
				_ => (state, None)
			}
		}
		ApplyResult(id, success) => match state.feed_request {
			Some(request) if request.http == id => advance(state, ApplyResult(request.feed, success))
			_ => (state, None)
		}
	}
}

advance : HttpClient, Sync.Action -> (HttpClient, HttpClient.Effect)
advance = |state, action| {
	(sync, effect) = Sync.update(state.sync, action)
	translate({ ..state, sync }, effect)
}

receive : HttpClient, { http : U64, feed : U64 }, HttpClient.HttpResult -> (HttpClient, HttpClient.Effect)
receive = |state, request, result| {
	decoded = decode_response(result)
	batch = decoded.map_ok(|(value, _)| value).map_err(
		|error| match error {
			InvalidPage => InvalidBatch
			_ => FetchFailure
		},
	)
	(sync, effect) = Sync.update(state.sync, BatchResult(request.feed, batch))
	next = { ..state, sync }
	match (effect, decoded) {
		(Apply(_, { cursor, has_more, events }), Ok((_, changes))) => (next, Apply(request.http, { cursor, has_more, events, changes }))
		(Failed(FetchFailure), Err(HttpStatus(status))) => ({ ..next, feed_request: None }, Failed(HttpStatus(status)))
		_ => translate(next, effect)
	}
}

translate : HttpClient, Sync.Effect -> (HttpClient, HttpClient.Effect)
translate = |state, effect| match effect {
	None | Apply(_, _) => (state, None)
	Fetch(feed, after) => {
		http = state.request_id + 1
		({ ..state, request_id: http, feed_request: Some({ http, feed }) }, Get(http, "/events?after=${after.to_str()}"))
	}
	Synced(cursor) => ({ ..state, feed_request: None }, Synced(cursor))
	Failed(error) => match error {
		Busy => (state, Failed(Busy))
		InvalidBatch => ({ ..state, feed_request: None }, Failed(InvalidPage))
		FetchFailure => ({ ..state, feed_request: None }, Failed(TransportFailure))
		ApplyFailure => ({ ..state, feed_request: None }, Failed(ApplyFailure))
	}
}

decode_response : HttpClient.HttpResult -> Try((Sync.Batch, List(HttpClient.Change)), [TransportFailure, HttpStatus(U16), InvalidPage])
decode_response = |result| {
	body = response_body(result)?
	raw = Str.from_utf8(body).map_err(|_| InvalidPage)?
	decode_page(raw)
}

decode_page : Str -> Try((Sync.Batch, List(HttpClient.Change)), [InvalidPage])
decode_page = |raw| {
	parsed : Try({ items : List({ event_id : Str, event_key ?: Str, created_at ?: Str, version : I64, data : SessionEvent.Encoded(_, _) }), has_more : Bool }, _)
	parsed = Json.parse(raw)
	{ items, has_more } = parsed.map_err(|_| InvalidPage)?
	var $events = []
	var $changes = []
	for item in items {
		id = item.event_id
		if !id.to_utf8().all(|byte| byte >= 48 and byte <= 57) {
			return Err(InvalidPage)
		}
		event_id = I64.from_str(id).map_err(|_| InvalidPage)?
		event_key = match item.?event_key {
			Ok(key) if Uuid.is_canonical(key) => Some(key)
			Ok(_) => return Err(InvalidPage)
			Err(MissingField) => None
		}
		event = SessionEvent.decode_nested(item.version, item.data).map_err(|_| InvalidPage)?
		created_at = match item.?created_at {
			Ok(stamp) => Some(stamp)
			Err(_) => None
		}
		$events = $events.append({ event_id, event_key, created_at, version: item.version, event })
		match change(event_id, event)? {
			Some(projected) => {
				$changes = $changes.append(projected)
			}
			None => {}
		}
	}
	Ok(({ events: $events, has_more }, $changes))
}

response_body : HttpClient.HttpResult -> Try(List(U8), [TransportFailure, HttpStatus(U16)])
response_body = |result| match result {
	TransportFailure => Err(TransportFailure)
	Response({ status, body }) if status >= 200 and status < 300 => Ok(body)
	Response({ status, .. }) => Err(HttpStatus(status))
}

message_body : HttpClient.Submission -> Try(Str, [InvalidSubmission])
message_body = |{ message, session_id, client_message_id }| {
	body : { message : Str, session_id ?: Str, client_message_id ?: Str }
	body = match session_id {
		None | Some("router") => { message: message }
		Some(id) if !id.trim().is_empty() and !message.trim().is_empty() => { message, session_id: id }
		Some(_) => return Err(InvalidSubmission)
	}
	match client_message_id {
		None => Ok(Json.to_str(body))
		Some(id) => {
			canonical = Uuid.canonical(id).map_err(|_| InvalidSubmission)?
			Ok(Json.to_str({ ..body, client_message_id: canonical }))
		}
	}
}

change : I64, SessionEvent.Event -> Try(HttpClient.Optional(HttpClient.Change), [InvalidPage])
change = |event_id, event| {
	projected : (Str, HttpClient.Kind)
	projected = match event {
		SessionCreated({ session_id, kind, title }) => match kind {
			Router => (session_id, Router(title))
			Worker => (session_id, Worker(title))
		}
		InitialMetadata({ session_id, title, summary }) => (session_id, Title({ title, summary }))
		SessionRenamed({ session_id, title }) => (session_id, Rename(title))
		SessionDeleted({ session_id }) => (session_id, Delete)
		UserReceived({ session_id, content, client_message_id }) =>
			(session_id, User({ content, client_message_id: message_id(client_message_id)?, destination_session_id: None }))
		DirectSubmitted({ session_id, to, content, client_message_id }) =>
			(session_id, User({ content, client_message_id: message_id(client_message_id)?, destination_session_id: Some(to) }))
		InstructionReceived({ session_id, source, content, client_message_id }) => {
			if source <= 0 or source >= event_id {
				return Err(InvalidPage)
			}
			(session_id, Instruction({ content, client_message_id: message_id(client_message_id)?, source_event_id: source }))
		}
		AssistantMessage({ session_id, content, phase, .. }) => (session_id, Assistant({ content, phase }))
		TurnFailed({ session_id, detail, .. }) => (session_id, TurnFailed(detail))
		_ => return Ok(None)
	}
	(session_id, kind) = projected
	Ok(Some({ event_id, session_id, kind }))
}

message_id : HttpClient.Optional(Str) -> Try(HttpClient.Optional(Str), [InvalidPage])
message_id = |id| match id {
	None => Ok(None)
	Some(text) => Uuid.canonical(text).map_ok(|canonical| Some(canonical)).map_err(|_| InvalidPage)
}

# Compare the legacy projection independently from the full event entries.
project_response : I64, HttpClient.HttpResult -> Try({ cursor : I64, has_more : Bool, changes : List(HttpClient.Change) }, HttpClient.Failure)
project_response = |after, result| {
	(fetching, effect) = HttpClient.update(HttpClient.init(after), Sync)
	id = match effect {
		Get(request_id, _) => request_id
		_ => crash "expected Get"
	}
	match HttpClient.update(fetching, HttpResult(id, result)) {
		(_, Apply(_, { cursor, has_more, changes, .. })) => Ok({ cursor, has_more, changes })
		(_, Synced(cursor)) => Ok({ cursor, has_more: False, changes: [] })
		(_, Failed(error)) => Err(error)
		_ => crash "expected an HTTP page result"
	}
}

project_page : I64, Str -> Try({ cursor : I64, has_more : Bool, changes : List(HttpClient.Change) }, HttpClient.Failure)
project_page = |after, raw| project_response(after, Response({ status: 200, body: raw.to_utf8() }))

expect {
	(_, first) = HttpClient.update(HttpClient.init(0), Sync)
	(_, last) = HttpClient.update(HttpClient.init(9223372036854775807), Sync)
	matches = |effect, expected| match effect {
		Get(_, path) => path == expected
		_ => False
	}
	matches(first, "/events?after=0") and matches(last, "/events?after=9223372036854775807")
}

expect {
	text = "hello \"Birdcage\"\n💬"
	session = "worker\\id"
	uuid = "01234567-89AB-4CDE-8F01-23456789ABCD"
	routed = Dict.single("message", text)
	targeted = routed.insert("session_id", session)
	decode : Try(Str, [InvalidSubmission]) -> Try(Dict(Str, Str), [InvalidSubmission])
	decode = |encoded| Json.parse(encoded?).map_err(|_| InvalidSubmission)
	decode(message_body({ message: text, session_id: None, client_message_id: None })) == Ok(routed) and
		decode(message_body({ message: text, session_id: Some(session), client_message_id: None })) == Ok(targeted) and
			decode(message_body({ message: text, session_id: Some("router"), client_message_id: Some(uuid) })) == Ok(routed.insert("client_message_id", uuid.with_ascii_lowercased()))
}

expect {
	["", " \t\r\n", "  　"].all(
		|blank| {
			message_body({ message: "hello", session_id: Some(blank), client_message_id: None }) == Err(InvalidSubmission) and
				message_body({ message: blank, session_id: Some("worker"), client_message_id: None }) == Err(InvalidSubmission) and
					message_body({ message: blank, session_id: Some("router"), client_message_id: None }).is_ok()
		},
	) and
		["", "no-uuid", "01234567-89ab-4cde-8f01-23456789abcg"].all(
			|id|
				message_body({ message: "hello", session_id: None, client_message_id: Some(id) }) == Err(InvalidSubmission),
		)
}

expect {
	raw =
		\\{"has_more":true,"items":[
		\\  {"event_id":"9007199254740993","created_at":"stamp","version":1,"data":{
		\\    "payload":{"session_id":"worker","turn_id":9007199254740993,"parent_id":9223372036854775807,"content":"done \\uD83D\\uDCAC","phase":"FinalAnswer"},
		\\    "kind":"AssistantMessage"}},
		\\  {"event_id":"9223372036854775807","created_at":"stamp","version":1,"data":{"kind":"TurnStarted","payload":{"session_id":"worker","input_id":9007199254740993}}}
		\\]}
	project_response(9007199254740992, Response({ status: 200, body: raw.to_utf8() })) == Ok({ cursor: 9223372036854775807, has_more: True, changes: [{ event_id: 9007199254740993, session_id: "worker", kind: Assistant({ content: "done 💬", phase: FinalAnswer }) }] })
}

expect {
	worker = "worker-id"
	router = "router"
	id = "01234567-89ab-4cde-8f01-23456789abcd"
	source = 9007199254740993.I64
	events : List((I64, SessionEvent.Event))
	events = [
		(2, SessionCreated({ session_id: router, kind: Router, title: Some("Inbox") })),
		(4, SessionCreated({ session_id: worker, kind: Worker, title: None })),
		(5, InitialMetadata({ session_id: worker, title: "Plan", summary: "Not a message" })),
		(6, SessionRenamed({ session_id: worker, title: Some("Custom") })),
		(7, SessionRenamed({ session_id: worker, title: None })),
		(8, UserReceived({ session_id: router, content: "go", client_message_id: None })),
		(9, SessionDeleted({ session_id: worker })),
		(10, AssistantMessage({ session_id: worker, turn_id: 9, parent_id: 9, content: "Checking", phase: Commentary })),
		(11, AssistantMessage({ session_id: worker, turn_id: 9, parent_id: 10, content: "Later", phase: Unspecified })),
		(12, TurnFailed({ session_id: worker, turn_id: 9, parent_id: 11, input_id: 8, detail: "Offline" })),
		(13, DirectSubmitted({ session_id: router, to: worker, content: "legacy", client_message_id: None })),
		(14, InstructionReceived({ session_id: worker, source: 13, content: "legacy", client_message_id: None })),
		(source, DirectSubmitted({ session_id: router, to: worker, content: "continue", client_message_id: Some(id) })),
		(source + 1, InstructionReceived({ session_id: worker, source, content: "continue", client_message_id: Some(id.with_ascii_uppercased()) })),
		(source + 2, ReportReceived({ session_id: router, worker_id: worker, summary: "Not shown" })),
	]
	changes : List(HttpClient.Change)
	changes = [
		{ event_id: 2, session_id: router, kind: Router(Some("Inbox")) },
		{ event_id: 4, session_id: worker, kind: Worker(None) },
		{ event_id: 5, session_id: worker, kind: Title({ title: "Plan", summary: "Not a message" }) },
		{ event_id: 6, session_id: worker, kind: Rename(Some("Custom")) },
		{ event_id: 7, session_id: worker, kind: Rename(None) },
		{ event_id: 8, session_id: router, kind: User({ content: "go", client_message_id: None, destination_session_id: None }) },
		{ event_id: 9, session_id: worker, kind: Delete },
		{ event_id: 10, session_id: worker, kind: Assistant({ content: "Checking", phase: Commentary }) },
		{ event_id: 11, session_id: worker, kind: Assistant({ content: "Later", phase: Unspecified }) },
		{ event_id: 12, session_id: worker, kind: TurnFailed("Offline") },
		{ event_id: 13, session_id: router, kind: User({ content: "legacy", client_message_id: None, destination_session_id: Some(worker) }) },
		{ event_id: 14, session_id: worker, kind: Instruction({ content: "legacy", client_message_id: None, source_event_id: 13 }) },
		{ event_id: source, session_id: router, kind: User({ content: "continue", client_message_id: Some(id), destination_session_id: Some(worker) }) },
		{ event_id: source + 1, session_id: worker, kind: Instruction({ content: "continue", client_message_id: Some(id), source_event_id: source }) },
	]
	rows = events.map(|(id_number, event)| wire_row(id_number.to_str(), 1, SessionEvent.encode(event)))
	project_page(0, wire_page(rows, False)) == Ok({ cursor: source + 2, has_more: False, changes })
}

expect {
	ignored = SessionEvent.encode(ReportReceived({ session_id: "router", worker_id: "worker", summary: "done" }))
	project_page(5, wire_page([], False)) == Ok({ cursor: 5, has_more: False, changes: [] }) and
		project_page(5, wire_page([wire_row("7", 1, ignored)], True)) == Ok({ cursor: 7, has_more: True, changes: [] })
}

expect {
	[
		"not JSON",
		"{}",
		"{\"items\":[],\"has_more\":true}",
		"{\"items\":[],\"has_more\":1}",
		"{\"items\":[{\"event_id\":1,\"version\":1,\"data\":{\"kind\":\"SessionDeleted\",\"payload\":{\"session_id\":\"worker\"}}}],\"has_more\":false}",
		wire_page([], False).concat(" trailing"),
	].all(|raw| project_page(0, raw) == Err(InvalidPage)) and
		project_response(0, Response({ status: 200, body: wire_page([], False).to_utf8().append(255) })) == Err(InvalidPage)
}

expect {
	data = SessionEvent.encode(SessionDeleted({ session_id: "worker" }))
	row = |id| wire_row(id, 1, data)
	[
		(2, ["2"]),
		(2, ["1"]),
		(0, ["2", "2"]),
		(0, ["2", "1"]),
	].concat(["0", "-1", "", "+2", "1_0", "1.0", "9223372036854775808"].map(|id| (-2, [id])))
		.all(|(after, ids)| project_page(after, wire_page(ids.map(row), False)) == Err(InvalidPage))
}

expect {
	valid = wire_row("1", 1, SessionEvent.encode(SessionDeleted({ session_id: "worker" })))
	[
		wire_row("2", 2, SessionEvent.encode(SessionDeleted({ session_id: "worker" }))),
		wire_row("2", 1, "null"),
		"{\"event_id\":\"2\",\"created_at\":42,\"version\":1,\"data\":{\"kind\":\"SessionDeleted\",\"payload\":{\"session_id\":\"worker\"}}}",
		wire_row("2", 1, "{\"kind\":\"Unknown\",\"payload\":{}}"),
		wire_row("2", 1, "{\"kind\":\"UserReceived\",\"payload\":{\"session_id\":\"router\"}}"),
		wire_row("2", 1, "{\"kind\":\"TurnStarted\",\"payload\":{\"session_id\":\"router\",\"input_id\":9223372036854775808}}"),
		wire_row("2", 1, "{\"kind\":\"UserReceived\",\"payload\":{\"session_id\":\"router\",\"content\":\"hi\",\"client_message_id\":\"invalid\"}}"),
	].all(|invalid| project_page(0, wire_page([valid, invalid], False)) == Err(InvalidPage))
}

expect {
	[-1, 0, 5, 6].all(
		|source|
			project_page(3, wire_page([instruction_row(source)], False)) == Err(InvalidPage),
	)
}

expect {
	project_page(3, wire_page([instruction_row(2)], False)) == Ok({
		cursor: 5,
		has_more: False,
		changes: [{ event_id: 5, session_id: "worker", kind: Instruction({ content: "legacy", client_message_id: None, source_event_id: 2 }) }],
	})
}

expect {
	(started, get) = HttpClient.update(HttpClient.init(7), Sync)
	(both, post) = HttpClient.update(started, Send({ message: "hello", session_id: None, client_message_id: None }))
	get_id = request_id(get)
	post_id = request_id(post)
	large = 9007199254740993.I64
	with_stamp = wire_row(large.to_str(), 1, "{\"kind\":\"TurnStarted\",\"payload\":{\"session_id\":\"worker\",\"input_id\":9007199254740992}}")
	without_stamp = "{\"event_id\":\"9007199254740995\",\"version\":1,\"data\":{\"kind\":\"ReportReceived\",\"payload\":{\"session_id\":\"router\",\"worker_id\":\"worker\",\"summary\":\"done\"}}}"
	result = HttpResult(get_id, Response({ status: 200, body: wire_page([with_stamp, without_stamp], True).to_utf8() }))
	(applying, effect) = HttpClient.update(both, result)
	(sending, duplicate) = HttpClient.update(applying, HttpResult(get_id, Response({ status: 200, body: [255, 0, 255] })))
	(continued, next) = HttpClient.update(sending, ApplyResult(get_id, True))
	(done_sending, sent) = HttpClient.update(continued, HttpResult(post_id, Response({ status: 204, body: [255] })))
	(next_state, stale) = HttpClient.update(done_sending, result)
	(done, failed) = HttpClient.update(next_state, HttpResult(request_id(next), Response({ status: 503, body: [255] })))
	entries : List(HttpClient.Entry)
	entries = [
		{ event_id: large, event_key: None, version: 1, created_at: Some("stamp"), event: TurnStarted({ session_id: "worker", input_id: large - 1 }) },
		{ event_id: large + 2, event_key: None, version: 1, created_at: None, event: ReportReceived({ session_id: "router", worker_id: "worker", summary: "done" }) },
	]
	get == Get(get_id, "/events?after=7") and get_id != post_id and
		effect == Apply(get_id, { cursor: large + 2, events: entries, has_more: True, changes: [] }) and
			HttpClient.cursor(applying) == 7 and duplicate == None and stale == None and sent == Sent and
				next == Get(request_id(next), "/events?after=9007199254740995") and request_id(next) != post_id and
					failed == Failed(HttpStatus(503)) and HttpClient.cursor(done) == large + 2
}

request_id : HttpClient.Effect -> U64
request_id = |effect| match effect {
	Get(id, _) | Post(id, _, _) => id
	_ => crash "expected Get or Post"
}

instruction_row : I64 -> Str
instruction_row = |source| wire_row("5", 1, SessionEvent.encode(InstructionReceived({ session_id: "worker", source, content: "legacy", client_message_id: None })))

wire_page : List(Str), Bool -> Str
wire_page = |rows, has_more| "{\"items\":[${Str.join_with(rows, ",")}],\"has_more\":${Json.to_str(has_more)}}"

wire_row : Str, I64, Str -> Str
wire_row = |id, version, data| "{\"event_id\":${Json.to_str(id)},\"version\":${version.to_str()},\"created_at\":\"stamp\",\"data\":${data}}"
