ToolRequest := [].{
	Request : [Read({ path : Str }), Write({ path : Str, content : Str }), Edit({ path : Str, oldText : Str, newText : Str }), Bash(Str), SendSummary(Str), SessionsList, SessionsSearch(Str), SessionsRead(Str, U32, U32), CreateSession(Str), SendToSession(Str, Str)]

	Failure : [NotFound, ParentNotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str), WriteFailed(Str), EmptyMatch, MatchNotFound, MultipleMatches, InvalidCommand, SandboxUnavailable(Str), ExecutionFailed(Str), StorageFailed(Str), SessionNotFound, InvalidTurnCount, EmptyInstruction, EmptyMessage, EmptySummary, IdGenerationFailed(Str)]
	Format : [Text, Tagged]

	decode : Str -> Try({ request : Request, format : Format }, Str)
	decode = |json| {
		parsed : Try({ v : U8, tool : Str, path ?: Str, content ?: Str, oldText ?: Str, newText ?: Str, command ?: Str, query ?: Str, offset ?: U32, count ?: U32, session_id ?: Str, text ?: Str }, _)
		parsed = Json.parse(json)
		request = parsed.map_err(|_| "Invalid tool request")?
		format = match request.v {
			1 => Text
			2 => Tagged
			_ => return Err("Unsupported tool request version")
		}
		tool = match request.tool {
			"read" => Ok(Read({ path: required(request.?path)? }))
			"write" => Ok(Write({ path: required(request.?path)?, content: required(request.?content)? }))
			"edit" => Ok(Edit({ path: required(request.?path)?, oldText: required(request.?oldText)?, newText: required(request.?newText)? }))
			"send_summary" => Ok(SendSummary(required(request.?text)?))
			"bash" => Ok(Bash(required(request.?command)?))
			"sessions_list" => Ok(SessionsList)
			"sessions_search" => Ok(SessionsSearch(required(request.?query)?))
			"sessions_read" => Ok(SessionsRead(required(request.?session_id)?, required(request.?offset)?, required(request.?count)?))
			"create_session" => Ok(CreateSession(required(request.?text)?))
			# Pinned programs may still use the old spelling.
			"send_to_session" | "correct_session" => Ok(SendToSession(required(request.?session_id)?, required(request.?text)?))
			_ => Err("Unknown tool")
		}
		Ok({ request: tool?, format })
	}

	# Pinned v1 guests may compare their error strings, including after a partial replay.
	encode_error : Format, Failure -> Str
	encode_error = |format, error| match format {
		Tagged => Json.to_str(error)
		Text => match error {
			NotFound | ParentNotFound => "No such file or directory"
			PermissionDenied => "Permission denied"
			InvalidPath => "InvalidPath"
			InvalidUtf8 => "InvalidUtf8"
			FileTooBig => "StreamTooLong"
			EmptyMatch => "oldText must not be empty"
			MatchNotFound => "oldText not found"
			MultipleMatches => "oldText matches more than once"
			InvalidCommand => "EmbeddedNul"
			SessionNotFound => "Session not found"
			InvalidTurnCount => "Expected a turn count from 1 to 20"
			EmptyInstruction | EmptyMessage | EmptySummary => "Expected a nonempty instruction"
			ReadFailed(detail) | WriteFailed(detail) | SandboxUnavailable(detail) | ExecutionFailed(detail) | StorageFailed(detail) | IdGenerationFailed(detail) => detail
		}
	}
}

required = |field| field.map_err(|_| "Invalid tool request")

expect ToolRequest.encode_error(Text, InvalidTurnCount) == "Expected a turn count from 1 to 20"
expect ToolRequest.encode_error(Text, NotFound) == "No such file or directory"
expect ToolRequest.decode("{\"path\":\"index.txt\",\"tool\":\"read\",\"v\":1}") == Ok({ request: Read({ path: "index.txt" }), format: Text })
expect ToolRequest.decode("{\"v\":2,\"tool\":\"read\",\"path\":\"index.txt\"}") == Ok({ request: Read({ path: "index.txt" }), format: Tagged })
expect ToolRequest.decode("{\"v\":3,\"tool\":\"read\",\"path\":\"index.txt\"}") == Err("Unsupported tool request version")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"other\"}") == Err("Unknown tool")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"read\"}") == Err("Invalid tool request")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"write\",\"path\":\"index.txt\"}") == Err("Invalid tool request")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"edit\",\"path\":\"index.txt\",\"oldText\":\"old\"}") == Err("Invalid tool request")
expect ToolRequest.decode("{\"v\":1,\"tool\":\"bash\"}") == Err("Invalid tool request")
