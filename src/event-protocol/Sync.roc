import Conversation
import SessionEvent
import UuidFormat

Sync := {
	committed_cursor : I64,
	request_id : U64,
	sync_phase : [Idle, Fetching(U64), Applying(U64, I64, Bool)],
	send_id : Optional(U64),
}.{
	Optional(a) : [None, Some(a)]

	## Reuse a client message UUID only for an explicit retry of the same text and target.
	Submission : { message : Str, session_id : Optional(Str), client_message_id : Optional(Str) }
	HttpResult : [TransportFailure, Response({ status : U16, body : List(U8) })]
	Action : [Sync, Send(Submission), HttpResult(U64, HttpResult), ApplyResult(U64, Bool)]
	Failure : [Busy, InvalidSubmission, InvalidPage, TransportFailure, ApplyFailure, HttpStatus(U16)]

	## Sent means HTTP acceptance, not a reply. Only sends with a UUID await durable storage.
	Effect : [Get(U64, Str), Post(U64, Str, Str), Apply(U64, Page), Synced(I64), Sent, Failed(Failure)]
	Page : { cursor : I64, has_more : Bool, changes : List(Change) }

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

	## Use the stored cursor for this server history, or zero for a fresh cache.
	## Discard callbacks from before init: request IDs start over.
	init : I64 -> Sync
	init = |committed_cursor| Sync.{ committed_cursor, request_id: 0, sync_phase: Idle, send_id: None }

	## The last acknowledged cursor, not the proposed cursor in an Apply effect.
	cursor : Sync -> I64
	cursor = |state| state.committed_cursor

	## Run actions serially against the latest state; one GET and one POST may be in flight together.
	## Run effects outside the package. Do not automatically retry POST.
	## Commit changes and the proposed cursor atomically before reporting ApplyResult(id, True).
	update : Sync, Action -> (Sync, Optional(Effect))
	update = |state, action| match action {
		Sync => match state.sync_phase {
			Idle => fetch(state)
			_ => (state, Some(Failed(Busy)))
		}
		Send(submission) => match state.send_id {
			Some(_) => (state, Some(Failed(Busy)))
			None => match message_body(submission) {
				Err(error) => (state, Some(Failed(error)))
				Ok(body) => {
					id = state.request_id + 1
					({ ..state, request_id: id, send_id: Some(id) }, Some(Post(id, "/message", body)))
				}
			}
		}
		HttpResult(id, result) => {
			if state.send_id == Some(id) {
				({ ..state, send_id: None }, Some(handle_send(result)))
			} else {
				match state.sync_phase {
					Fetching(pending) if pending == id => handle_fetch({ ..state, sync_phase: Idle }, id, result)
					_ => (state, None)
				}
			}
		}
		ApplyResult(id, success) => match state.sync_phase {
			Applying(pending, proposed, has_more) if pending == id => {
				idle = { ..state, sync_phase: Idle }
				if success {
					committed = { ..idle, committed_cursor: proposed }
					if has_more {
						fetch(committed)
					} else {
						(committed, Some(Synced(proposed)))
					}
				} else {
					(idle, Some(Failed(ApplyFailure)))
				}
			}
			_ => (state, None)
		}
	}
}

fetch : Sync -> (Sync, Sync.Optional(Sync.Effect))
fetch = |state| {
	id = state.request_id + 1
	({ ..state, request_id: id, sync_phase: Fetching(id) }, Some(Get(id, "/events?after=${state.committed_cursor.to_str()}")))
}

handle_send : Sync.HttpResult -> Sync.Effect
handle_send = |result| match response_body(result) {
	Ok(_) => Sent
	Err(error) => Failed(error)
}

handle_fetch : Sync, U64, Sync.HttpResult -> (Sync, Sync.Optional(Sync.Effect))
handle_fetch = |state, id, result| {
	match project_response(state.committed_cursor, result) {
		Err(error) => (state, Some(Failed(error)))
		Ok(page) if page.cursor == state.committed_cursor => (state, Some(Synced(page.cursor)))
		Ok(page) => ({ ..state, sync_phase: Applying(id, page.cursor, page.has_more) }, Some(Apply(id, page)))
	}
}

project_response : I64, Sync.HttpResult -> Try(Sync.Page, [TransportFailure, HttpStatus(U16), InvalidPage])
project_response = |after, result| {
	body = response_body(result)?
	raw = Str.from_utf8(body).map_err(|_| InvalidPage)?
	project_page(after, raw)
}

response_body : Sync.HttpResult -> Try(List(U8), [TransportFailure, HttpStatus(U16)])
response_body = |result| match result {
	TransportFailure => Err(TransportFailure)
	Response({ status, body }) if status >= 200 and status < 300 => Ok(body)
	Response({ status, .. }) => Err(HttpStatus(status))
}

message_body : Sync.Submission -> Try(Str, [InvalidSubmission])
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
			canonical = UuidFormat.canonical(id).map_err(|_| InvalidSubmission)?
			Ok(Json.to_str({ ..body, client_message_id: canonical }))
		}
	}
}

project_page : I64, Str -> Try(Sync.Page, [InvalidPage])
project_page = |after, raw| {
	parsed : Try({ items : List({ event_id : Str, version : I64, data : SessionEvent.Encoded(_, _) }), has_more : Bool }, _)
	parsed = Json.parse(raw)
	{ items, has_more } = parsed.map_err(|_| InvalidPage)?
	if has_more and items.is_empty() {
		return Err(InvalidPage)
	}
	var $cursor = after
	var $changes = []
	for item in items {
		id = item.event_id
		if !id.to_utf8().all(|byte| byte >= 48 and byte <= 57) {
			return Err(InvalidPage)
		}
		event_id = I64.from_str(id).map_err(|_| InvalidPage)?
		if event_id <= 0 or event_id <= $cursor {
			return Err(InvalidPage)
		}
		event = SessionEvent.decode_nested(item.version, item.data).map_err(|_| InvalidPage)?
		match change(event_id, event)? {
			Some(projected) => {
				$changes = $changes.append(projected)
			}
			None => {}
		}
		$cursor = event_id
	}
	Ok({ cursor: $cursor, has_more, changes: $changes })
}

change : I64, SessionEvent.Event -> Try(Sync.Optional(Sync.Change), [InvalidPage])
change = |event_id, event| {
	projected : (Str, Sync.Kind)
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

message_id : Sync.Optional(Str) -> Try(Sync.Optional(Str), [InvalidPage])
message_id = |id| match id {
	None => Ok(None)
	Some(text) => UuidFormat.canonical(text).map_ok(|canonical| Some(canonical)).map_err(|_| InvalidPage)
}

expect {
	(_, first) = Sync.update(Sync.init(0), Sync)
	(_, last) = Sync.update(Sync.init(9223372036854775807), Sync)
	first == Some(Get(1, "/events?after=0")) and last == Some(Get(1, "/events?after=9223372036854775807"))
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
	changes : List(Sync.Change)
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

instruction_row : I64 -> Str
instruction_row = |source| wire_row("5", 1, SessionEvent.encode(InstructionReceived({ session_id: "worker", source, content: "legacy", client_message_id: None })))

wire_page : List(Str), Bool -> Str
wire_page = |rows, has_more| "{\"items\":[${Str.join_with(rows, ",")}],\"has_more\":${Json.to_str(has_more)}}"

wire_row : Str, I64, Str -> Str
wire_row = |id, version, data| "{\"event_id\":${Json.to_str(id)},\"version\":${version.to_str()},\"created_at\":\"stamp\",\"data\":${data}}"
