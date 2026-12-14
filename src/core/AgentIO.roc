import AgentTurn
import Repl
import OpenAI
import Storage

AgentIO := [].{
	Model : List(OpenAI.InputItem) => Try(List(OpenAI.Reply), OpenAI.Error)
	Tool : AgentTurn.Call => Try(Str, Str)
	Runtime : {
		model : Model,
		tool : Tool,
		messages : (() => Try(List(Str), Storage.Error)),
		accept : (AgentTurn.Block => Try(Storage.BlockResult, Storage.Error)),
		save : (AgentTurn.Call, Str => Try({}, Storage.Error)),
		finish : (Str => Try(Bool, Storage.Error)),
		fail : (Str => Try({}, Storage.Error)),
	}

	drive! : AgentTurn.State, Runtime => Try({}, Str)
	drive! = |initial, runtime| {
		var $state = initial
		while $state.phase != Done {
			action = perform!(runtime, $state)?
			$state = AgentTurn.update($state, action)
		}
		Ok({})
	}

	perform! : Runtime, AgentTurn.State => Try(AgentTurn.Action, Str)
	perform! = |runtime, state| {
		messages! = runtime.messages
		model! = runtime.model
		accept! = runtime.accept
		tool! = runtime.tool
		save! = runtime.save
		finish! = runtime.finish
		fail! = runtime.fail
		match state.phase {
			CheckingMessages | CheckingAfterFailure(_) => Ok(Messages(messages!().map_err(Storage.error_message)?))
			AwaitingModel => Ok(ModelReplied(model!(state.conversation.input).map_err(OpenAI.error_message)))
			CommittingBlock(block) => Ok(BlockChecked(accept!(block).map_err(Storage.error_message)?))
			RunningTool(call) => Ok(ToolCompleted(tool!(call)))
			CommittingResult(call, output) => {
				save!(call, output).map_err(Storage.error_message)?
				Ok(ResultSaved)
			}
			Finishing(text) => Ok(FinishAttempted(finish!(text).map_err(Storage.error_message)?))
			CommittingFailure(detail) => {
				fail!(detail).map_err(Storage.error_message)?
				Ok(FailureSaved)
			}
			LeaveOpen(detail) => Err(detail)
			Done => Err("Cannot perform a finished turn")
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
		event_id = match call.event_id {
			WorkerCall(id) => id.to_str()
			RouterCall(id) => id
		}
		result = match repl_source(call.arguments) {
			Ok(source) => runtime.run!(event_id, source)?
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
