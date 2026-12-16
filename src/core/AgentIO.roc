import AgentSession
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
	)

	commit! : Storage, Str, I64, AgentSession.Write => Try(AgentSession.Ack, Storage.Error)
	commit! = |storage, session, turn, write| match write {
		Attach(batch) => {
			storage.attach_messages!(turn, batch)?
			Ok(Attached)
		}
		Accept(items) => Ok(BlockAccepted(storage.accept_block!(session, turn, items)?))
		Save(call, output) => {
			storage.finish_call!(session, turn, call, output)?
			Ok(ResultSaved)
		}
		Finish(answer) => {
			storage.finish_turn!(session, turn, Ok(answer))?
			Ok(FinishSaved)
		}
		Fail(detail) => {
			message = if session == Storage.router_session_id {
				"Routing stopped for turn ${turn.to_str()}: ${detail}"
			} else {
				"Session ${session} failed: ${detail}"
			}
			storage.finish_turn!(session, turn, Err(message))?
			Ok(FailureSaved)
		}
	}

	run_tool! : Repl, Storage.PendingCall => Try(Str, Str)
	run_tool! = |runtime, call| {
		result = match repl_source(call.arguments) {
			Ok(source) => runtime.run!(call.event_id, source)?
			Err(detail) => Err(detail)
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

repl_source : Str -> Try(Str, Str)
repl_source = |arguments| {
	parsed : Try({ source : Str }, _)
	parsed = Json.parse(arguments)
	{ source } = parsed.map_err(|_| "expected {source: string}")?
	Repl.validate_source(source)
}

expect {
	encoded = Json.to_str([repl_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "repl", strict: True, parameters: { additionalProperties: False } }])
}
