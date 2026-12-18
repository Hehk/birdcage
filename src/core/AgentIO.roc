import AgentSession
import Conversation
import Storage
import SessionEvent
import Repl
import OpenAI

AgentIO := [].{

	request! = |key, tools, input| OpenAI.request!(
		key,
		{
			model: "gpt-6.2-sol",
			input,
			store: False,
			text: { format: { type: "text" } },
			include: ["reasoning.encrypted_content"],
			reasoning: { effort: "medium" },
			tools: [repl_tool(tools)],
		},
	).map_err(OpenAI.error_message)

	load! : Storage, Str => Try({ id : I64, opening : Str, conversation : Conversation }, Str)
	load! = |storage, session| {
		{ id, input_id, history } = storage.open_turn!(session).map_err(Storage.error_message)?
		{ opening, events } = replay(input_id, history)?
		Ok({ id, opening, conversation: Conversation.init([]).apply(events)? })
	}

	commit! : Storage, Str, I64, AgentSession.Write => Try(AgentSession.Ack, Storage.Error)
	commit! = |storage, session, turn, write| {
		changes = turn_changes(session, turn, write)
		result = storage.append_events!(session, turn, changes)?
		match (result, write) {
			(Appended(events), Accept(_)) => Ok(BlockAccepted(events.keep_if(is_tool_call).map(|row| row.id)))
			(Appended(_), Save(_, _)) => Ok(ResultSaved)
			(_, Fail(_)) => Ok(FailureSaved)
			(AlreadyClosed, Accept(items)) if Conversation.ends_turn(items) => Ok(BlockAccepted([]))
			(AlreadyClosed, _) => Err(TurnNotFound(turn))
		}
	}

	run_tool! : Repl, Conversation.PendingCall => Try(Str, Str)
	run_tool! = |runtime, { event_id, call }| {
		result = match call.tool {
			Repl({ source }) => runtime.run!(event_id, source)?
		}
		match result {
			Ok(text) => Ok(text)
			Err(detail) => Ok("Error: ${detail}")
		}
	}
}

is_tool_call = |row| match row.event {
	ToolCalled(_) => True
	_ => False
}

turn_changes : Str, I64, AgentSession.Write -> List(SessionEvent.Change)
turn_changes = |session, turn, write| match write {
	Accept(items) => {
		replies = items.map(|item| Reply(item))
		if Conversation.ends_turn(items) {
			replies.append(Succeeded)
		} else {
			replies
		}
	}
	Save(call, output) => [Result(call.event_id, output)]
	Fail(detail) if session == Storage.router_session_id => [Failed("Routing stopped for turn ${turn.to_str()}: ${detail}")]
	Fail(detail) => [Failed("Session ${session} failed: ${detail}")]
}

replay : I64, Storage.History -> Try({ opening : Str, events : List(Conversation.Event) }, Str)
replay = |input_id, history| {
	var $opening = None
	var $events = []
	for { id, event } in history {
		item = match event {
			UserReceived({ content, .. }) | InstructionReceived({ content, .. }) => Some(Message({ role: User, content }))
			ReportReceived(report) => Some(Message({ role: Worker, content: SessionEvent.report_text(report) }))
			# Direct deliveries are context for the router's next turn, not its current one.
			DirectSubmitted({ content, .. }) if id < input_id => Some(Message({ role: Direct, content }))
			DirectSubmitted(_) | TurnStarted(_) => None
			AssistantMessage({ content, phase, .. }) => Some(Assistant(content, phase))
			ReasoningReceived({ content, .. }) => Some(Reasoning(content))
			ToolCalled({ call_id, tool, .. }) => Some(Call(id, { call_id, tool }))
			ToolReturned({ call_event_id, output, .. }) => Some(ToolResult({ call_event_id, output }))
			TurnSucceeded(_) => Some(Finished(Ok({})))
			TurnFailed({ detail, .. }) => Some(Finished(Err(detail)))
			SessionCreated(_) | InitialMetadata(_) | SessionRenamed(_) | SessionDeleted(_) => None
		}
		match item {
			Some(Message(message)) if id == input_id => {
				$opening = Some(message.content)
				$events = $events.append(Message(message))
			}
			Some(value) => {
				$events = $events.append(value)
			}
			None => {}
		}
	}
	match $opening {
		Some(opening) => Ok({ opening, events: $events })
		None => Err("Missing opening message")
	}
}

ReplTool : { type : Str, name : Str, strict : Bool, description : Str, parameters : { type : Str, properties : { source : { type : Str } }, required : List(Str), additionalProperties : Bool } }

repl_tool : Str -> ReplTool
repl_tool = |api| {
	type: "function",
	name: "repl",
	strict: True,
	description: "Write only the body of Roc main! in source. Birdcage supplies the app, platform, imports and braces. No Markdown fences. Your platform\n\n```roc\n${api}```",
	parameters: { type: "object", properties: { source: { type: "string" } }, required: ["source"], additionalProperties: False },
}

expect {
	encoded = Json.to_str([repl_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "repl", strict: True, parameters: { additionalProperties: False } }])
}
