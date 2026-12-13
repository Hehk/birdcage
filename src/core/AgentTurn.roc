import Repl
import OpenAI

AgentTurn := [].{
	Call : { name : Str, call_id : Str, arguments : Str, event_id : Str }
	State : { input : List(OpenAI.InputItem), calls : List(Call), round : U64, answer : [Pending, Answer(Str)] }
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

	run_tool! : Repl, Call => Try(Str, Str)
	run_tool! = |runtime, call| {
		result = match repl_source(call.arguments) {
			Ok(source) => runtime.run!({ name: call.name, event_id: call.event_id }, source)?
			Err(detail) => Err(detail)
		}
		match result {
			Ok(text) => Ok(text)
			Err(detail) => Ok("Error: ${detail}")
		}
	}

	with_output = |state, call, output| { ..state, input: state.input.append(OpenAI.tool_output(call.call_id, output)) }

	batch : State, List(OpenAI.Reply), [Live, Replay] -> Try(State, Str)
	batch = |state, replies, origin| {
		var $calls = []
		var $texts = []
		for item in replies {
			match item {
				ToolCall(call) => {
					known_tool = call.name == "repl" or (origin == Replay and call.name == "codemode")
					if !known_tool or call.call_id.trim().is_empty() or $calls.any(|c| c.call_id == call.call_id) {
						return Err("Invalid tool call")
					}
					$calls = $calls.append({ name: call.name, call_id: call.call_id, arguments: call.arguments, event_id: "" })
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
		Ok({ ..state, input: state.input.concat(replies.map(OpenAI.replay_item)), round: state.round + 1, calls: $calls, answer })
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
