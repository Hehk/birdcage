import AgentSession
import Conversation
import Storage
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

	commit! : Storage, Str, I64, AgentSession.Write => Try(AgentSession.Ack, Storage.Error)
	commit! = |storage, session, turn, write| match write {
		Accept(items) => Ok(BlockAccepted(storage.accept_block!(session, turn, items)?))
		Save(call, output) => {
			storage.finish_call!(session, turn, call, output)?
			Ok(ResultSaved)
		}
		Fail(detail) => {
			message = if session == Storage.router_session_id {
				"Routing stopped for turn ${turn.to_str()}: ${detail}"
			} else {
				"Session ${session} failed: ${detail}"
			}
			storage.fail_turn!(session, turn, message)?
			Ok(FailureSaved)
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
