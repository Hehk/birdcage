app [events_path, message_body, page] { events: "../event-protocol/main.roc", pf: platform "../../platform/client/main.roc" }

import events.Conversation
import events.SessionEvent

events_path : I64 -> Str
events_path = |after| "/events?after=${after.to_str()}"

message_body : Str, Str, Str -> Str
message_body = |message, session_id, id| {
	routed = session_id.is_empty() or session_id == "router"
	if !routed and (session_id.trim().is_empty() or message.trim().is_empty()) {
		# An empty result is reserved for bridge failures.
		return "null"
	}
	body : { message : Str, session_id ?: Str, client_message_id ?: Str }
	body = if routed {
		{ message }
	} else {
		{ message, session_id }
	}
	Json.to_str(
		if id.is_empty() {
			body
		} else {
			{ ..body, client_message_id: id.with_ascii_lowercased() }
		},
	)
}

page : I64, Str -> Str
page = |after, raw| match project_page(after, raw) {
	Ok(projected) => Json.to_str(projected)
	Err(InvalidPage) => ""
}

Change : {
	kind : Str,
	event_id : I64,
	session_id : Str,
	value : Str,
	client_message_id ?: Str,
	destination_session_id ?: Str,
	source_event_id ?: I64,
	summary ?: Str,
	phase ?: Str,
}

Page : { cursor : I64, has_more : Bool, changes : List(Change) }

project_page : I64, Str -> Try(Page, [InvalidPage])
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
		match change(event_id, event) {
			Some(projected) => {
				$changes = $changes.append(projected)
			}
			None => {}
		}
		$cursor = event_id
	}
	Ok({ cursor: $cursor, has_more, changes: $changes })
}

change : I64, SessionEvent.Event -> [None, Some(Change)]
change = |event_id, event| {
	projected : Change
	projected = match event {
		SessionCreated({ session_id, kind, title }) => {
			name = match kind {
				Router => "router"
				Worker => "worker"
			}
			{ kind: name, event_id, session_id, value: title_text(title) }
		}
		InitialMetadata({ session_id, title, summary }) => { kind: "title", event_id, session_id, value: title, summary }
		SessionRenamed({ session_id, title }) => { kind: "rename", event_id, session_id, value: title_text(title) }
		SessionDeleted({ session_id }) => { kind: "delete", event_id, session_id, value: "" }
		UserReceived({ session_id, content, client_message_id }) =>
			with_message_id({ kind: "user", event_id, session_id, value: content }, client_message_id)
		DirectSubmitted({ session_id, to, content, client_message_id }) =>
			with_message_id({ kind: "user", event_id, session_id, value: content, destination_session_id: to }, client_message_id)
		InstructionReceived({ session_id, source, content, client_message_id }) =>
			with_message_id({ kind: "instruction", event_id, session_id, value: content, source_event_id: source }, client_message_id)
		AssistantMessage({ session_id, content, phase, .. }) => {
			name = match Conversation.phase_name(phase) {
				Some(text) => text
				None => "unspecified"
			}
			{ kind: "assistant", event_id, session_id, value: content, phase: name }
		}
		TurnFailed({ session_id, detail, .. }) => { kind: "turn_failed", event_id, session_id, value: detail }
		_ => return None
	}
	Some(projected)
}

with_message_id : Change, SessionEvent.Option(Str) -> Change
with_message_id = |projected, id| match id {
	None => projected
	Some(client_message_id) => { ..projected, client_message_id }
}

title_text : SessionEvent.Option(Str) -> Str
title_text = |title| match title {
	Some(text) => text
	None => ""
}

expect events_path(0) == "/events?after=0" and events_path(9223372036854775807) == "/events?after=9223372036854775807"

expect {
	text = "hello \"Birdcage\"\n💬"
	session = "worker\\id"
	uuid = "01234567-89AB-4CDE-8F01-23456789ABCD"
	route : Try(Dict(Str, Str), _)
	route = Json.parse(message_body(text, "", ""))
	direct : Try(Dict(Str, Str), _)
	direct = Json.parse(message_body(text, session, ""))
	identified : Try(Dict(Str, Str), _)
	identified = Json.parse(message_body(text, session, uuid))
	routed = Dict.single("message", text)
	targeted = routed.insert("session_id", session)
	route == Ok(routed) and direct == Ok(targeted) and identified == Ok(targeted.insert("client_message_id", "01234567-89ab-4cde-8f01-23456789abcd"))
}

expect {
	raw =
		\\{"has_more":true,"items":[
		\\  {"event_id":"9007199254740993","created_at":"stamp","version":1,"data":{
		\\    "payload":{"session_id":"worker","turn_id":9007199254740993,"parent_id":9223372036854775807,"content":"done \\uD83D\\uDCAC","phase":"FinalAnswer"},
		\\    "kind":"AssistantMessage"}},
		\\  {"event_id":"9223372036854775807","created_at":"stamp","version":1,"data":{"kind":"TurnStarted","payload":{"session_id":"worker","input_id":9007199254740993}}}
		\\]}
	actual : Try(Page, _)
	actual = Json.parse(page(9007199254740992, raw))
	actual == Ok({ cursor: 9223372036854775807, has_more: True, changes: [{ kind: "assistant", event_id: 9007199254740993, session_id: "worker", value: "done 💬", phase: "final_answer" }] })
}

expect {
	worker = "worker-id"
	router = "router"
	events : List((I64, SessionEvent.Event))
	events = [
		(2, SessionCreated({ session_id: router, kind: Router, title: Some("Inbox") })),
		(4, SessionCreated({ session_id: worker, kind: Worker, title: None })),
		(5, InitialMetadata({ session_id: worker, title: "Plan", summary: "Not a message" })),
		(6, SessionRenamed({ session_id: worker, title: Some("Custom") })),
		(7, SessionRenamed({ session_id: worker, title: None })),
		(8, UserReceived({ session_id: router, content: "go", client_message_id: None })),
		(9, DirectSubmitted({ session_id: router, to: worker, content: "continue", client_message_id: None })),
		(10, InstructionReceived({ session_id: worker, source: 9, content: "continue", client_message_id: None })),
		(11, SessionDeleted({ session_id: worker })),
		(12, ReportReceived({ session_id: router, worker_id: worker, summary: "Not shown" })),
	]
	rows = events.map(|(id, event)| wire_row(id.to_str(), 1, SessionEvent.encode(event)))
	actual : Try(Page, _)
	actual = Json.parse(page(0, wire_page(rows, False)))
	changes : List(Change)
	changes = [
		{ kind: "router", event_id: 2, session_id: router, value: "Inbox" },
		{ kind: "worker", event_id: 4, session_id: worker, value: "" },
		{ kind: "title", event_id: 5, session_id: worker, value: "Plan", summary: "Not a message" },
		{ kind: "rename", event_id: 6, session_id: worker, value: "Custom" },
		{ kind: "rename", event_id: 7, session_id: worker, value: "" },
		{ kind: "user", event_id: 8, session_id: router, value: "go" },
		{ kind: "user", event_id: 9, session_id: router, value: "continue", destination_session_id: worker },
		{ kind: "instruction", event_id: 10, session_id: worker, value: "continue", source_event_id: 9 },
		{ kind: "delete", event_id: 11, session_id: worker, value: "" },
	]
	actual == Ok({ cursor: 12, has_more: False, changes })
}

expect {
	ignored = SessionEvent.encode(ReportReceived({ session_id: "router", worker_id: "worker", summary: "done" }))
	empty : Try(Page, _)
	empty = Json.parse(page(5, wire_page([], False)))
	internal : Try(Page, _)
	internal = Json.parse(page(5, wire_page([wire_row("7", 1, ignored)], True)))
	empty == Ok({ cursor: 5, has_more: False, changes: [] }) and internal == Ok({ cursor: 7, has_more: True, changes: [] })
}

expect {
	[
		"not JSON",
		"{}",
		"{\"items\":[],\"has_more\":true}",
		"{\"items\":[],\"has_more\":1}",
		"{\"items\":[{\"event_id\":1,\"version\":1,\"data\":{\"kind\":\"SessionDeleted\",\"payload\":{\"session_id\":\"worker\"}}}],\"has_more\":false}",
		wire_page([], False).concat(" trailing"),
	].all(|raw| page(0, raw) == "")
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
		.all(|(after, ids)| page(after, wire_page(ids.map(row), False)) == "")
}

expect {
	valid = wire_row("1", 1, SessionEvent.encode(SessionDeleted({ session_id: "worker" })))
	[
		wire_row("2", 2, SessionEvent.encode(SessionDeleted({ session_id: "worker" }))),
		wire_row("2", 1, "null"),
		wire_row("2", 1, "{\"kind\":\"Unknown\",\"payload\":{}}"),
		wire_row("2", 1, "{\"kind\":\"UserReceived\",\"payload\":{\"session_id\":\"router\"}}"),
		wire_row("2", 1, "{\"kind\":\"TurnStarted\",\"payload\":{\"session_id\":\"worker\",\"input_id\":9223372036854775808}}"),
	].all(|invalid| page(0, wire_page([valid, invalid], False)) == "")
}

wire_page : List(Str), Bool -> Str
wire_page = |rows, has_more| "{\"items\":[${Str.join_with(rows, ",")}],\"has_more\":${Json.to_str(has_more)}}"

wire_row : Str, I64, Str -> Str
wire_row = |id, version, data| "{\"event_id\":${Json.to_str(id)},\"version\":${version.to_str()},\"created_at\":\"stamp\",\"data\":${data}}"
