import OpenAI

AgentTurn := [].{
	Call : { name : Str, call_id : Str, arguments : Str, event_id : Str }
	ModelResult : Try(List(OpenAI.Reply), Str)
	round_limit : U64
	round_limit = 64

	classify : List(OpenAI.Reply) -> Try([Answer(Str), Calls(List(OpenAI.ToolCall))], Str)
	classify = |replies| {
		var $calls = []
		var $texts = []
		for item in replies {
			match item {
				ToolCall(call) => {
					if call.name != "codemode" or call.call_id.trim().is_empty() or $calls.any(|c| c.call_id == call.call_id) {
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
		if $calls.is_empty() {
			Ok(Answer(Str.join_with($texts, "")))
		} else {
			Ok(Calls($calls))
		}
	}
}
