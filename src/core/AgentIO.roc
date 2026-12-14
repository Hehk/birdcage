import AgentTurn
import Repl
import OpenAI
import Storage

AgentIO := [].{
	Model : List(OpenAI.InputItem) => Try(List(OpenAI.Reply), OpenAI.Error)
	Tool : AgentTurn.Call => Try(Str, Str)
	Log : {
		messages : (() => Try(List(Str), Storage.Error)),
		accept : (AgentTurn.Block => Try(Storage.BlockResult, Storage.Error)),
		save : (AgentTurn.Call, Str => Try({}, Storage.Error)),
		finish : (Str => Try(Bool, Storage.Error)),
		fail : (Str => Try({}, Storage.Error)),
	}

	drive! : (AgentTurn.State, AgentTurn.Cmd), Model, Tool, Log => Try({}, Str)
	drive! = |initial, model!, tool!, log| {
		messages! = log.messages
		accept! = log.accept
		save! = log.save
		finish! = log.finish
		fail! = log.fail
		var $next = initial
		while True {
			(state, cmd) = $next
			action = match cmd {
				CheckMessages => Messages(messages!().map_err(Storage.error_message)?)
				RequestModel(input) => ModelReplied(model!(input).map_err(OpenAI.error_message))
				AcceptBlock(block) => BlockChecked(accept!(block).map_err(Storage.error_message)?)
				RunTool(call) => ToolCompleted(tool!(call))
				SaveResult(call, output) => {
					save!(call, output).map_err(Storage.error_message)?
					ResultSaved({ call_event_id: call.event_id, output })
				}
				TryFinish(text) => FinishAttempted(finish!(text).map_err(Storage.error_message)?)
				Fail(detail) => return fail!(detail).map_err(Storage.error_message)
				LeaveOpen(detail) => return Err(detail)
				Done => return Ok({})
			}
			$next = AgentTurn.update(state, action)
		}
	}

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

	run_tool! : Repl, AgentTurn.Call => Try(Str, Str)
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
