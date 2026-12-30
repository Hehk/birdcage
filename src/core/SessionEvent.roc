import Conversation

SessionEvent := [].{
	Option(a) : [None, Some(a)]
	Event : [
		SessionCreated({ session_id : Str, kind : [Router, Worker], title : Option(Str) }),
		InitialMetadata({ session_id : Str, title : Str, summary : Str }),
		SessionRenamed({ session_id : Str, title : Option(Str) }),
		SessionDeleted({ session_id : Str }),
		UserReceived({ session_id : Str, content : Str }),
		ReportReceived({ session_id : Str, worker_id : Str, summary : Str }),
		DirectSubmitted({ session_id : Str, to : Str, content : Str }),
		InstructionReceived({ session_id : Str, source : I64, content : Str }),
		TurnStarted({ session_id : Str, input_id : I64 }),
		AssistantMessage({ session_id : Str, turn_id : I64, parent_id : I64, content : Str, phase : Conversation.Phase }),
		ReasoningReceived({ session_id : Str, turn_id : I64, parent_id : I64, content : Str }),
		ToolCalled({ session_id : Str, turn_id : I64, parent_id : I64, call_id : Str, tool : Conversation.Tool }),
		ToolReturned({ session_id : Str, turn_id : I64, parent_id : I64, call_event_id : I64, output : Str }),
		TurnSucceeded({ session_id : Str, turn_id : I64, parent_id : I64, input_id : I64 }),
		TurnFailed({ session_id : Str, turn_id : I64, parent_id : I64, input_id : I64, detail : Str }),
		ModelInputAccepted({ session_id : Str, turn_id : I64, through_id : I64, input_tokens : Option(I64), reasoning_omitted : Bool }),
		ContextCompacted({ session_id : Str, turn_id : I64, through_id : I64, summary : Str, keep_receipts : Bool }),
	]

	Change : [InputAccepted({ through_id : I64, input_tokens : Option(I64), reasoning_omitted : Bool }), Reply(Conversation.Reply), Result(I64, Str), Succeeded, Failed(Str)]

	advances_turn : Change -> Bool
	advances_turn = |change| match change {
		InputAccepted(_) => False
		_ => True
	}

	turn_event : Str, I64, I64, I64, Change -> Event
	turn_event = |session_id, turn_id, input_id, parent_id, change| match change {
		InputAccepted({ through_id, input_tokens, reasoning_omitted }) => ModelInputAccepted({ session_id, turn_id, through_id, input_tokens, reasoning_omitted })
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
		UserReceived(payload) => envelope("UserReceived", payload)
		ReportReceived(payload) => envelope("ReportReceived", payload)
		DirectSubmitted(payload) => envelope("DirectSubmitted", payload)
		InstructionReceived(payload) => envelope("InstructionReceived", payload)
		TurnStarted(payload) => envelope("TurnStarted", payload)
		AssistantMessage(payload) => envelope("AssistantMessage", payload)
		ReasoningReceived(payload) => envelope("ReasoningReceived", payload)
		ToolCalled(payload) => envelope("ToolCalled", payload)
		ToolReturned(payload) => envelope("ToolReturned", payload)
		TurnSucceeded(payload) => envelope("TurnSucceeded", payload)
		TurnFailed(payload) => envelope("TurnFailed", payload)
		ModelInputAccepted(payload) => envelope("ModelInputAccepted", payload)
		ContextCompacted(payload) => envelope("ContextCompacted", payload)
	}

	decode : I64, Str -> Try(Event, [Malformed, UnsupportedVersion(I64)])
	decode = |stored_version, data| match stored_version {
		1 => decode_v1(data)
		_ => Err(UnsupportedVersion(stored_version))
	}

	report_text : { session_id : Str, worker_id : Str, summary : Str } -> Str
	report_text = |{ worker_id, summary, .. }| Json.to_str({ session_id: worker_id, summary })
}

envelope = |kind, payload| Json.to_str({ kind, payload })

# Keep a cursor for each field so kind can follow payload without decoding it twice.
JsonValue(cursor, encoding) := { cursor : cursor, encoding : encoding }.{
	parser_for = |encoding| |cursor| {
		skipped : Try(_, [InvalidJson(Str)])
		skipped = encoding.skip_record_field(cursor)
		Ok({ value: JsonValue.{ cursor, encoding }, rest: skipped? })
	}
}

decode_v1 = |data| {
	parsed : Try(Dict(Str, JsonValue(_, _)), _)
	parsed = Json.parse(data)
	fields = parsed.map_err(|_| Malformed)?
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
		"UserReceived" => UserReceived(read(payload)?)
		"ReportReceived" => ReportReceived(read(payload)?)
		"DirectSubmitted" => DirectSubmitted(read(payload)?)
		"InstructionReceived" => InstructionReceived(read(payload)?)
		"TurnStarted" => TurnStarted(read(payload)?)
		"AssistantMessage" => AssistantMessage(read(payload)?)
		"ReasoningReceived" => ReasoningReceived(read(payload)?)
		"ToolCalled" => ToolCalled(read(payload)?)
		"ToolReturned" => ToolReturned(read(payload)?)
		"TurnSucceeded" => TurnSucceeded(read(payload)?)
		"TurnFailed" => TurnFailed(read(payload)?)
		"ModelInputAccepted" => ModelInputAccepted(read(payload)?)
		"ContextCompacted" => ContextCompacted(read(payload)?)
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

expect {
	accepted = InputAccepted({ through_id: 6, input_tokens: None, reasoning_omitted: False })
	reply = Reply(Assistant("done", FinalAnswer))
	!SessionEvent.advances_turn(accepted) and SessionEvent.advances_turn(reply) and
		SessionEvent.turn_event("session", 4, 3, 5, accepted) == ModelInputAccepted({ session_id: "session", turn_id: 4, through_id: 6, input_tokens: None, reasoning_omitted: False }) and
			SessionEvent.turn_event("session", 4, 3, 5, reply) == AssistantMessage({ session_id: "session", turn_id: 4, parent_id: 5, content: "done", phase: FinalAnswer })
}

expect {
	data = \\{"kind":"UserReceived","payload":{"session_id":"router","content":"hello"}}
	event = UserReceived({ session_id: "router", content: "hello" })
	SessionEvent.decode(1, data) == Ok(event) and SessionEvent.decode(1, SessionEvent.encode(event)) == Ok(event)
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
		UserReceived({ session_id: "router", content: "💬\n\"abc\"" }),
		ReportReceived({ session_id: "router", worker_id: session_id, summary: "done" }),
		DirectSubmitted({ session_id: "router", to: session_id, content: "hello" }),
		InstructionReceived({ session_id, source: 9007199254740992, content: "hello" }),
		TurnStarted({ session_id, input_id: 9007199254740992 }),
		ModelInputAccepted({ session_id, turn_id, through_id: parent_id, input_tokens: Some(800000), reasoning_omitted: False }),
		ModelInputAccepted({ session_id, turn_id, through_id: parent_id, input_tokens: None, reasoning_omitted: True }),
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
	data = \\{"kind":"ContextCompacted","payload":{"session_id":"worker","turn_id":9007199254740992,"through_id":9007199254740993,"summary":"First line\\nSecond line 💬","keep_receipts":true}}
	event = ContextCompacted({ session_id: "worker", turn_id: 9007199254740992, through_id: 9007199254740993, summary: "First line\nSecond line 💬", keep_receipts: True })
	SessionEvent.decode(1, data) == Ok(event) and SessionEvent.decode(1, SessionEvent.encode(event)) == Ok(event)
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
		\\{"kind":"TurnStarted","payload":{"session_id":"router","input_id":9223372036854775808}}
		,
		\\{"kind":"AssistantMessage","payload":{"session_id":"worker","turn_id":2,"parent_id":3,"content":"done","phase":"Unknown"}}
	].all(|data| SessionEvent.decode(1, data) == Err(Malformed))
}
