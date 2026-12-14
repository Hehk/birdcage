import Repl
import OpenAI

AgentTurn := [].{
	State(call) : { input : List(OpenAI.InputItem), calls : List(call), round : U64, answer : [Pending, Answer(Str)] }
	Batch : State(OpenAI.ToolCall)
	Error : [TurnFailed(Str), LeaveTurnOpen(Str)]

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

	run_tool! : Repl, Str, Str => Try(Str, Str)
	run_tool! = |runtime, event_id, arguments| {
		result = match repl_source(arguments) {
			Ok(source) => runtime.run!(event_id, source)?
			Err(detail) => Err(detail)
		}
		match result {
			Ok(text) => Ok(text)
			Err(detail) => Ok("Error: ${detail}")
		}
	}

	with_output = |state, call, output| { ..state, input: state.input.append(OpenAI.tool_output(call.call_id, output)) }

	with_calls : Batch, List(call) -> State(call)
	with_calls = |{ input, round, answer, .. }, calls| { input, round, answer, calls }

	batch : State(call), List(OpenAI.Reply) -> Try(Batch, Str)
	batch = |state, replies| {
		var $calls = []
		var $texts = []
		for item in replies {
			match item {
				ToolCall(call) => {
					if call.name != "repl" or call.call_id.trim().is_empty() or $calls.any(|c| c.call_id == call.call_id) {
						return Err("Invalid tool call")
					}
					$calls = $calls.append(call)
				}
				Text(text) => {
					$texts = $texts.append(text)
				}
				Reasoning(_) => {}
			}
		}
		answer = if $calls.is_empty() {
			Answer(Str.join_with($texts, ""))
		} else {
			Pending
		}
		Ok({ input: state.input.concat(replies.map(OpenAI.replay_item)), round: state.round + 1, calls: $calls, answer })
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
