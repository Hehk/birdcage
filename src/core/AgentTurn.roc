import OpenAI

AgentTurn := [].{
	Call : { name : Str, call_id : Str, arguments : Str, event_id : Str }
	State : { input : List(OpenAI.InputItem), calls : List(Call), round : U64, answer : Str }
	Error : [TurnFailed(Str), CheckpointFailed(Str)]

	request! = |key, tools, input| OpenAI.request!(
		key,
		{
			model: "gpt-6.2-sol",
			input,
			store: False,
			text: { format: { type: "text" } },
			include: ["reasoning.encrypted_content"],
			reasoning: { effort: "medium" },
			tools: [OpenAI.codemode_tool(tools)],
		},
	)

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
