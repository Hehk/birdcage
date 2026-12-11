ToolRequest := [].{
	Request : [Read({ path : Str }), Write({ path : Str, content : Str }), Edit({ path : Str, oldText : Str, newText : Str }), Bash(Str), SendSummary(Str), SessionsList, SessionsSearch(Str), SessionsRead(Str, U32, U32), CreateSession(Str), SendToSession(Str, Str), CorrectSession(Str, Str, Str)]

	decode : Str -> Try(Request, Str)
	decode = |json| {
		parsed : Try({ v : U8, tool : Str, path ?: Str, content ?: Str, oldText ?: Str, newText ?: Str, command ?: Str, query ?: Str, offset ?: U32, count ?: U32, session_id ?: Str, turn_id ?: Str, text ?: Str }, _)
		parsed = Json.parse(json)
		request = parsed.map_err(|_| "Invalid tool request")?
		if request.v != 1 {
			return Err("Unsupported tool request version")
		}
		match request.tool {
			"read" => Ok(Read({ path: required(request.?path)? }))
			"write" => Ok(Write({ path: required(request.?path)?, content: required(request.?content)? }))
			"edit" => Ok(Edit({ path: required(request.?path)?, oldText: required(request.?oldText)?, newText: required(request.?newText)? }))
			"send_summary" => Ok(SendSummary(required(request.?text)?))
			"bash" => Ok(Bash(required(request.?command)?))
			"sessions_list" => Ok(SessionsList)
			"sessions_search" => Ok(SessionsSearch(required(request.?query)?))
			"sessions_read" => Ok(SessionsRead(required(request.?session_id)?, required(request.?offset)?, required(request.?count)?))
			"create_session" => Ok(CreateSession(required(request.?text)?))
			"send_to_session" => Ok(SendToSession(required(request.?session_id)?, required(request.?text)?))
			"correct_session" => Ok(CorrectSession(required(request.?session_id)?, required(request.?turn_id)?, required(request.?text)?))
			_ => Err("Unknown tool")
		}
	}
}

required = |field| field.map_err(|_| "Invalid tool request")

expect ToolRequest.decode("{\"path\":\"index.txt\",\"tool\":\"read\",\"v\":1}") == Ok(Read({ path: "index.txt" }))
expect ToolRequest.decode("{\"v\":2,\"tool\":\"read\",\"path\":\"index.txt\"}") == Err("Unsupported tool request version")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"other\"}") == Err("Unknown tool")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"read\"}") == Err("Invalid tool request")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"write\",\"path\":\"index.txt\"}") == Err("Invalid tool request")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"edit\",\"path\":\"index.txt\",\"oldText\":\"old\"}") == Err("Invalid tool request")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"bash\"}") == Err("Invalid tool request")
