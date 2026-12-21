import Conversation

SessionEvent := [].{
	Encoded(cursor, encoding) : JsonValue(cursor, encoding)
	Option(a) : [None, Some(a)]
	Event : [
		SessionCreated({ session_id : Str, kind : [Router, Worker], title : Option(Str) }),
		InitialMetadata({ session_id : Str, title : Str, summary : Str }),
		SessionRenamed({ session_id : Str, title : Option(Str) }),
		SessionDeleted({ session_id : Str }),
		UserReceived({ session_id : Str, content : Str, client_message_id : Option(Str) }),
		ReportReceived({ session_id : Str, worker_id : Str, summary : Str }),
		DirectSubmitted({ session_id : Str, to : Str, content : Str, client_message_id : Option(Str) }),
		InstructionReceived({ session_id : Str, source : I64, content : Str, client_message_id : Option(Str) }),
		TurnStarted({ session_id : Str, input_id : I64 }),
		AssistantMessage({ session_id : Str, turn_id : I64, parent_id : I64, content : Str, phase : Conversation.Phase }),
		ReasoningReceived({ session_id : Str, turn_id : I64, parent_id : I64, content : Str }),
		ToolCalled({ session_id : Str, turn_id : I64, parent_id : I64, call_id : Str, tool : Conversation.Tool }),
		ToolReturned({ session_id : Str, turn_id : I64, parent_id : I64, call_event_id : I64, output : Str }),
		TurnSucceeded({ session_id : Str, turn_id : I64, parent_id : I64, input_id : I64 }),
		TurnFailed({ session_id : Str, turn_id : I64, parent_id : I64, input_id : I64, detail : Str }),
	]

	Change : [Reply(Conversation.Reply), Result(I64, Str), Succeeded, Failed(Str)]

	turn_event : Str, I64, I64, I64, Change -> Event
	turn_event = |session_id, turn_id, input_id, parent_id, change| match change {
		Reply(Assistant(content, phase)) => AssistantMessage({ session_id, turn_id, parent_id, content, phase })
		Reply(Reasoning(content)) => ReasoningReceived({ session_id, turn_id, parent_id, content })
		Reply(ToolCall({ call_id, tool })) => ToolCalled({ session_id, turn_id, parent_id, call_id, tool })
		Result(call_event_id, output) => ToolReturned({ session_id, turn_id, parent_id, call_event_id, output })
		Succeeded => TurnSucceeded({ session_id, turn_id, parent_id, input_id })
		Failed(detail) => TurnFailed({ session_id, turn_id, parent_id, input_id, detail })
	}

	version : I64
	version = 1

	encode : Event -> Str
	encode = |event| match event {
		SessionCreated(payload) => envelope("SessionCreated", payload)
		InitialMetadata(payload) => envelope("InitialMetadata", payload)
		SessionRenamed(payload) => envelope("SessionRenamed", payload)
		SessionDeleted(payload) => envelope("SessionDeleted", payload)
		UserReceived({ session_id, content, client_message_id }) => match client_message_id {
			None => envelope("UserReceived", { session_id, content })
			Some(id) => envelope("UserReceived", { session_id, content, client_message_id: id })
		}
		ReportReceived(payload) => envelope("ReportReceived", payload)
		DirectSubmitted({ session_id, to, content, client_message_id }) => match client_message_id {
			None => envelope("DirectSubmitted", { session_id, to, content })
			Some(id) => envelope("DirectSubmitted", { session_id, to, content, client_message_id: id })
		}
		InstructionReceived({ session_id, source, content, client_message_id }) => match client_message_id {
			None => envelope("InstructionReceived", { session_id, source, content })
			Some(id) => envelope("InstructionReceived", { session_id, source, content, client_message_id: id })
		}
		TurnStarted(payload) => envelope("TurnStarted", payload)
		AssistantMessage(payload) => envelope("AssistantMessage", payload)
		ReasoningReceived(payload) => envelope("ReasoningReceived", payload)
		ToolCalled(payload) => envelope("ToolCalled", payload)
		ToolReturned(payload) => envelope("ToolReturned", payload)
		TurnSucceeded(payload) => envelope("TurnSucceeded", payload)
		TurnFailed(payload) => envelope("TurnFailed", payload)
	}

	decode : I64, Str -> Try(Event, [Malformed, UnsupportedVersion(I64)])
	decode = |stored_version, data| {
		check_version(stored_version)?
		fields = Json.parse(data).map_err(|_| Malformed)?
		decode_fields(fields)
	}

	decode_nested : I64, Encoded(_, _) -> Try(Event, [Malformed, UnsupportedVersion(I64)])
	decode_nested = |stored_version, encoded| {
		check_version(stored_version)?
		decode_fields(read(encoded)?)
	}

	report_text : { session_id : Str, worker_id : Str, summary : Str } -> Str
	report_text = |{ worker_id, summary, .. }| Json.to_str({ session_id: worker_id, summary })
}

check_version = |stored_version| if stored_version == SessionEvent.version {
	Ok({})
} else {
	Err(UnsupportedVersion(stored_version))
}

envelope = |kind, payload| Json.to_str({ kind, payload })

# Keep the original cursor so decoding never round-trips numbers through a generic JSON value.
JsonValue(cursor, encoding) := { cursor : cursor, encoding : encoding }.{
	parser_for = |encoding| |cursor| {
		skipped : Try(_, [InvalidJson(Str)])
		skipped = encoding.skip_record_field(cursor)
		Ok({ value: JsonValue.{ cursor, encoding }, rest: skipped? })
	}
}

decode_fields : Dict(Str, JsonValue(_, _)) -> Try(SessionEvent.Event, [Malformed])
decode_fields = |fields| {
	if fields.len() != 2 {
		return Err(Malformed)
	}
	kind = read(fields.get("kind").map_err(|_| Malformed)?)?
	payload = fields.get("payload").map_err(|_| Malformed)?
	event : SessionEvent.Event
	event = match kind {
		"SessionCreated" => SessionCreated(read(payload)?)
		"InitialMetadata" => InitialMetadata(read(payload)?)
		"SessionRenamed" => SessionRenamed(read(payload)?)
		"SessionDeleted" => SessionDeleted(read(payload)?)
		"UserReceived" => {
			p : { session_id : Str, content : Str, client_message_id ?: Str }
			p = read(payload)?
			UserReceived({ session_id: p.session_id, content: p.content, client_message_id: option(p.?client_message_id) })
		}
		"ReportReceived" => ReportReceived(read(payload)?)
		"DirectSubmitted" => {
			p : { session_id : Str, to : Str, content : Str, client_message_id ?: Str }
			p = read(payload)?
			DirectSubmitted({ session_id: p.session_id, to: p.to, content: p.content, client_message_id: option(p.?client_message_id) })
		}
		"InstructionReceived" => {
			p : { session_id : Str, source : I64, content : Str, client_message_id ?: Str }
			p = read(payload)?
			InstructionReceived({ session_id: p.session_id, source: p.source, content: p.content, client_message_id: option(p.?client_message_id) })
		}
		"TurnStarted" => TurnStarted(read(payload)?)
		"AssistantMessage" => AssistantMessage(read(payload)?)
		"ReasoningReceived" => ReasoningReceived(read(payload)?)
		"ToolCalled" => ToolCalled(read(payload)?)
		"ToolReturned" => ToolReturned(read(payload)?)
		"TurnSucceeded" => TurnSucceeded(read(payload)?)
		"TurnFailed" => TurnFailed(read(payload)?)
		_ => return Err(Malformed)
	}
	Ok(event)
}

read : JsonValue(_, _) -> Try(a, [Malformed]) where [a.Json.Parseable([InvalidJson(Str), MissingRequiredField(Str)])]
read = |JsonValue.{ encoding, cursor }| {
	Shape : a
	parse = Shape.parser_for(encoding)
	Ok(parse(cursor).map_err(|_| Malformed)?.value)
}

option : Try(a, [MissingField]) -> SessionEvent.Option(a)
option = |field| match field {
	Ok(value) => Some(value)
	Err(_) => None
}

expect {
	[
		("UserReceived", "\"content\":\"hello\",\"session_id\":\"router\"", |client_message_id| UserReceived({ session_id: "router", content: "hello", client_message_id })),
		("DirectSubmitted", "\"content\":\"hello\",\"session_id\":\"router\",\"to\":\"worker\"", |client_message_id| DirectSubmitted({ session_id: "router", to: "worker", content: "hello", client_message_id })),
		("InstructionReceived", "\"content\":\"hello\",\"session_id\":\"worker\",\"source\":9007199254740993", |client_message_id| InstructionReceived({ session_id: "worker", source: 9007199254740993, content: "hello", client_message_id })),
	].all(
		|(kind, payload, event)| {
			id = "01234567-89ab-cdef-0123-456789abcdef"
			old_data = "{\"kind\":\"${kind}\",\"payload\":{${payload}}}"
			new_data = "{\"kind\":\"${kind}\",\"payload\":{\"client_message_id\":\"${id}\",${payload}}}"
			SessionEvent.decode(1, old_data) == Ok(event(None)) and wire_id(event(None)) == Ok(None) and
				SessionEvent.decode(1, new_data) == Ok(event(Some(id))) and wire_id(event(Some(id))) == Ok(Some(id)) and
					SessionEvent.decode(1, SessionEvent.encode(event(Some(id)))) == Ok(event(Some(id)))
		},
	)
}

wire_id = |event| {
	parsed : Try({ payload : { client_message_id ?: Str } }, _)
	parsed = Json.parse(SessionEvent.encode(event))
	Ok(option(parsed?.payload.?client_message_id))
}

expect {
	session_id = "session"
	turn_id = 9007199254740993.I64
	parent_id = turn_id + 5
	events : List(SessionEvent.Event)
	events = [
		SessionCreated({ session_id: "router", kind: Router, title: Some("Router") }),
		SessionCreated({ session_id, kind: Worker, title: None }),
		InitialMetadata({ session_id, title: "Goal", summary: "Plan" }),
		SessionRenamed({ session_id, title: Some("New title") }),
		SessionRenamed({ session_id, title: None }),
		SessionDeleted({ session_id: session_id }),
		UserReceived({ session_id: "router", content: "💬\n\"abc\"", client_message_id: None }),
		ReportReceived({ session_id: "router", worker_id: session_id, summary: "done" }),
		DirectSubmitted({ session_id: "router", to: session_id, content: "hello", client_message_id: None }),
		InstructionReceived({ session_id, source: 9007199254740992, content: "hello", client_message_id: None }),
		TurnStarted({ session_id, input_id: 9007199254740992 }),
		AssistantMessage({ session_id, turn_id, parent_id, content: "checking", phase: Commentary }),
		AssistantMessage({ session_id, turn_id, parent_id, content: "done", phase: FinalAnswer }),
		AssistantMessage({ session_id, turn_id, parent_id, content: "ok", phase: Unspecified }),
		ReasoningReceived({ session_id, turn_id, parent_id, content: "{opaque}" }),
		ToolCalled({ session_id, turn_id, parent_id, call_id: "abc", tool: Repl({ source: "💬\n\"abc\"" }) }),
		ToolReturned({ session_id, turn_id, parent_id, call_event_id: parent_id, output: "" }),
		TurnSucceeded({ session_id, turn_id, parent_id, input_id: 9007199254740992 }),
		TurnFailed({ session_id, turn_id, parent_id, input_id: 9007199254740992, detail: "offline" }),
	]
	events.all(|event| SessionEvent.decode(1, SessionEvent.encode(event)) == Ok(event))
}

expect {
	data =
		\\{"payload":{"session_id":"worker","turn_id":9007199254740993,"parent_id":9223372036854775807,"content":"done \\uD83D\\uDCAC","phase":"FinalAnswer"},"kind":"AssistantMessage"}
	SessionEvent.decode(1, data) == Ok(AssistantMessage({ session_id: "worker", turn_id: 9007199254740993, parent_id: 9223372036854775807, content: "done 💬", phase: FinalAnswer }))
}

expect {
	text = \\{"session_id":"worker","summary":"done"}
	SessionEvent.report_text({ session_id: "router", worker_id: "worker", summary: "done" }) == text
}

expect {
	SessionEvent.decode(2, "not JSON") == Err(UnsupportedVersion(2)) and
		SessionEvent.decode(9223372036854775807, "{}") == Err(UnsupportedVersion(9223372036854775807))
}

expect {
	[
		"not JSON",
		\\{"kind":"Unknown","payload":{}}
		,
		\\{"payload":{"session_id":"router","content":"hello"}}
		,
		\\{"kind":"SessionDeleted"}
		,
		\\{"kind":"UserReceived","session":"router","version":1,"payload":{"session_id":"router","content":"hello"}}
		,
		\\{"kind":"UserReceived","payload":{"session_id":"router"}}
		,
		\\{"kind":"UserReceived","payload":{"content":"hello"}}
		,
		\\{"kind":"SessionRenamed","payload":{"session_id":"worker"}}
		,
		\\{"kind":"UserReceived","payload":{"session_id":"router","content":42}}
		,
		\\{"kind":"UserReceived","payload":{"session_id":"router","content":"hello","client_message_id":null}}
		,
		\\{"kind":"DirectSubmitted","payload":{"session_id":"router","to":"worker","content":"hello","client_message_id":{"Some":"abc"}}}
		,
		\\{"kind":"TurnStarted","payload":{"session_id":"router","input_id":9223372036854775808}}
		,
		\\{"kind":"AssistantMessage","payload":{"session_id":"worker","turn_id":2,"parent_id":3,"content":"done","phase":"Unknown"}}
	].all(|data| SessionEvent.decode(1, data) == Err(Malformed))
}
