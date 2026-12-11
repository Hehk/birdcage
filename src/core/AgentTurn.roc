import Codemode
import OpenAI

AgentTurn := [].{
	Call : { name : Str, call_id : Str, arguments : Str, event_id : Str }
	State : { input : List(OpenAI.InputItem), calls : List(Call), round : U64, answer : Str }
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
			tools: [codemode_tool(tools)],
		},
	)

	run_tool! : Codemode, Call => Try(Str, Str)
	run_tool! = |runtime, call| {
		result = match codemode_source(call.arguments) {
			Ok(source) => runtime.run!(call.event_id, source)?
			Err(detail) => Err(detail)
		}
		match result {
			Ok(text) => Ok(text)
			Err(detail) => Ok("Error: ${detail}")
		}
	}

	with_output = |state, call, output| { ..state, input: state.input.append(OpenAI.tool_output(call.call_id, output)) }

	batch : State, List(OpenAI.Reply) -> Try(State, Str)
	batch = |state, replies| {
		var $calls = []
		var $texts = []
		for item in replies {
			match item {
				ToolCall(call) => {
					if call.name != "codemode" or call.call_id.trim().is_empty() or $calls.any(|c| c.call_id == call.call_id) {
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
			Str.join_with($texts, "")
		} else {
			""
		}
		if $calls.is_empty() and answer.trim().is_empty() {
			return Err("Model returned no terminal answer")
		}
		Ok({ ..state, input: state.input.concat(replies.map(OpenAI.replay_item)), round: state.round + 1, calls: $calls, answer })
	}
}

CodemodeTool : { type : Str, name : Str, strict : Bool, description : Str, parameters : { type : Str, properties : { source : { type : Str } }, required : List(Str), additionalProperties : Bool } }

codemode_tool : Str -> CodemodeTool
codemode_tool = |api| {
	type: "function",
	name: "codemode",
	strict: True,
	description: "Write only the body of Roc main! in source. Birdcage supplies the app, platform, imports and braces. No Markdown fences. Your platform\n\n```roc\n${api}```",
	parameters: { type: "object", properties: { source: { type: "string" } }, required: ["source"], additionalProperties: False },
}

codemode_source : Str -> Try(Str, Str)
codemode_source = |arguments| {
	parsed : Try({ source : Str }, _)
	parsed = Json.parse(arguments)
	{ source } = parsed.map_err(|_| "expected {source: string}")?
	Codemode.validate_source(source)
}

expect codemode_source(Json.to_str({ source: "  Ok(\"雪\")\n" })) == Ok("  Ok(\"雪\")\n")
expect codemode_source("{}").is_err() and codemode_source("{\"source\":1}").is_err()
expect codemode_source("{\"source\":\" \"}").is_err()
expect {
	encoded = Json.to_str([codemode_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "codemode", strict: True, parameters: { additionalProperties: False } }])
}
