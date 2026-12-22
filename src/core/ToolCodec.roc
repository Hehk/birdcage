import events.Conversation

ToolCodec := [].{
	decode : Str, Str, Str -> Try(Conversation.ToolCall, [InvalidToolCall])
	decode = |call_id, name, arguments| {
		if name != "repl" or call_id.trim().is_empty() {
			return Err(InvalidToolCall)
		}
		parsed : Try({ source : Str }, _)
		parsed = Json.parse(arguments)
		args = parsed.map_err(|_| InvalidToolCall)?
		Ok({ call_id, tool: Repl(args) })
	}

	name : Conversation.Tool -> Str
	name = |tool| match tool {
		Repl(_) => "repl"
	}

	arguments : Conversation.Tool -> Str
	arguments = |tool| match tool {
		Repl(args) => Json.to_str(args)
	}
}
