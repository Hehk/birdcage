import pf.Http
import Echo

OpenAI := [].{
	Error : [TransportError(Str), HttpError(U16, Str), InvalidUnicode, InvalidResponse, ResponseNotCompleted({ status : Str, reason : Str }), MissingContent, MissingText, Refused, InvalidToolCall]
	SummaryPart : { type : Str, text : Str }
	Output : { type : Str, content ?: List({ type : Str, text ?: Str }), call_id ?: Str, name ?: Str, arguments ?: Str, id ?: Str, summary ?: List(SummaryPart), encrypted_content ?: Str }
	ToolCall : { call_id : Str, name : Str, arguments : Str }
	ReasoningItem : { id : Str, encrypted_content : Str, summary : List(SummaryPart) }
	Reply : [Text(Str), ToolCall(ToolCall), Reasoning(ReasoningItem)]
	Response : { status : Str, output : List(Output) }

	Message : { role : Str, content : Str }
	InputItem : {
		type : Str,
		role ?: Str,
		content ?: Str,
		call_id ?: Str,
		name ?: Str,
		arguments ?: Str,
		output ?: Str,
		id ?: Str,
		summary ?: List(SummaryPart),
		encrypted_content ?: Str,
	}

	message_item : Message -> InputItem
	message_item = |{ role, content }| { type: "message", role, content }

	replay_item : Reply -> InputItem
	replay_item = |reply| match reply {
		Text(content) => message_item({ role: "assistant", content })
		ToolCall({ call_id, name, arguments }) => { type: "function_call", call_id, name, arguments }
		Reasoning({ id, encrypted_content, summary }) => { type: "reasoning", id, encrypted_content, summary }
	}

	tool_output : Str, Str -> InputItem
	tool_output = |call_id, output| { type: "function_call_output", call_id, output }
	FunctionTool : { type : Str, name : Str, description : Str, strict : Bool, parameters : { type : Str, properties : { text ?: { type : Str }, path ?: { type : Str }, content ?: { type : Str }, command ?: { type : Str } }, required : List(Str), additionalProperties : Bool } }

	RequestPayload : {
		model : Str,
		input : List(InputItem),
		store : Bool,
		include : List(Str),
		reasoning : { effort : Str },
		tools : List(FunctionTool),
	}

	request : Str, Str, List(InputItem) -> Http.Request
	request = |key, model, input| {
		echo : FunctionTool
		echo = {
			type: "function",
			name: Echo.name,
			description: "Return the provided text unchanged.",
			strict: True,
			parameters: {
				type: "object",
				properties: { text: { type: "string" } },
				required: ["text"],
				additionalProperties: False,
			},
		}
		read : FunctionTool
		read = {
			type: "function",
			name: "read",
			description: "Read a UTF-8 file (up to 64 KiB) at a relative path inside the session workspace.",
			strict: True,
			parameters: {
				type: "object",
				properties: { path: { type: "string" } },
				required: ["path"],
				additionalProperties: False,
			},
		}
		write : FunctionTool
		write = {
			type: "function",
			name: "write",
			description: "Create or replace a UTF-8 file at a relative path inside the session workspace. The parent directory must exist.",
			strict: True,
			parameters: {
				type: "object",
				properties: { path: { type: "string" }, content: { type: "string" } },
				required: ["path", "content"],
				additionalProperties: False,
			},
		}
		bash : FunctionTool
		bash = {
			type: "function",
			name: "bash",
			description: "Run a Bash command in the session workspace without network access. Returns exit status and up to 64 KiB of combined stdout and stderr. Times out after 30 seconds.",
			strict: True,
			parameters: {
				type: "object",
				properties: { command: { type: "string" } },
				required: ["command"],
				additionalProperties: False,
			},
		}
		payload : RequestPayload
		payload = { model, input, store: False, include: ["reasoning.encrypted_content"], reasoning: { effort: "medium" }, tools: [echo, read, write, bash] }
		{
			method: "POST",
			url: "https://api.openai.com/v1/responses",
			headers: [
				{ name: "Authorization", value: "Bearer ${key}" },
				{ name: "Content-Type", value: "application/json" },
			],
			body: Json.to_str(payload).to_utf8(),
			timeout_ms: 60000,
		}
	}

	send! : Str, Str, List(InputItem) => Try(List(Reply), Error)
	send! = |key, model, input| {
		http_response = Http.send!(request(key, model, input)).map_err(|error| TransportError(error))?
		decode(http_response.status, http_response.body)
	}

	decode : U16, List(U8) -> Try(List(Reply), Error)
	decode = |status, body| {
		json = Str.from_utf8(body).map_err(|_| InvalidUnicode)?
		if status < 200 or status >= 300 {
			error : Try({ error : { message : Str } }, _)
			error = Json.parse(json)
			return match error {
				Ok(value) => Err(HttpError(status, value.error.message))
				Err(_) => Err(HttpError(status, "Unexpected error response"))
			}
		}
		parsed : Try(Response, _)
		parsed = Json.parse(json)
		response = parsed.map_err(|_| InvalidResponse)?
		if response.status != "completed" {
			details : Try({ incomplete_details : { reason : Str } }, _)
			details = Json.parse(json)
			reason = match details {
				Ok(value) => value.incomplete_details.reason
				Err(_) => ""
			}
			return Err(ResponseNotCompleted({ status: response.status, reason }))
		}
		var $replies : List(Reply)
		var $replies = []
		for output in response.output {
			if output.type == "function_call" {
				call_id = output.?call_id.map_err(|_| InvalidToolCall)?
				name = output.?name.map_err(|_| InvalidToolCall)?
				arguments = output.?arguments.map_err(|_| InvalidToolCall)?
				$replies = $replies.append(ToolCall({ call_id, name, arguments }))
			} else if output.type == "reasoning" {
				match (output.?id, output.?encrypted_content) {
					(Ok(id), Ok(encrypted_content)) => {
						$replies = $replies.append(Reasoning({ id, encrypted_content, summary: output.?summary ?? [] }))
					}
					_ => {}
				}
			} else if output.type == "message" {
				var $message_parts = []
				content = output.?content.map_err(|_| MissingContent)?
				for part in content {
					match part.type {
						"output_text" => {
							text = part.?text.map_err(|_| MissingText)?
							$message_parts = $message_parts.append(text)
						}
						"refusal" => return Err(Refused)
						_ => {}
					}
				}
				if !$message_parts.is_empty() {
					$replies = $replies.append(Text(Str.join_with($message_parts, "")))
				}
			}
		}
		Ok($replies)
	}
}

expect {
	messages = [{ role: "user", content: "Hello \"world\"\n🦜" }, { role: "assistant", content: "Hi" }]
	input = messages.map(OpenAI.message_item)
	request = OpenAI.request("test-key", "test-model", input)
	body : Try(OpenAI.RequestPayload, _)
	body = Json.parse(Str.from_utf8(request.body) ?? "")
	payload_matches = match body {
		Ok(payload) => payload.model == "test-model" and payload.input == input and payload.include == ["reasoning.encrypted_content"] and !payload.store and payload.reasoning.effort == "medium"
		Err(_) => False
	}
	request.method == "POST" and
		request.url == "https://api.openai.com/v1/responses" and
			request.headers == [
				{ name: "Authorization", value: "Bearer test-key" },
				{ name: "Content-Type", value: "application/json" },
			] and
				payload_matches
}

request_tools : List(OpenAI.FunctionTool)
request_tools = {
	request = OpenAI.request("test-key", "test-model", [])
	body : Try({ tools : List(OpenAI.FunctionTool) }, _)
	body = Json.parse(Str.from_utf8(request.body) ?? "")
	match body {
		Ok({ tools }) => tools
		Err(_) => []
	}
}

has_strict_schema : OpenAI.FunctionTool, List(Str) -> Bool
has_strict_schema = |tool, required| {
	is_function = tool.type == "function" and tool.strict
	is_object = tool.parameters.type == "object" and !tool.parameters.additionalProperties
	is_function and is_object and tool.parameters.required == required
}

expect request_tools.map(|tool| tool.name) == ["echo", "read", "write", "bash"]

expect request_tools.any(
	|tool| {
		valid_schema = tool.name == "bash" and has_strict_schema(tool, ["command"])
		valid_schema and tool.parameters.properties.?command == Ok({ type: "string" })
	},
)

expect request_tools.any(
	|tool| {
		valid_schema = tool.name == "echo" and has_strict_schema(tool, ["text"])
		valid_schema and tool.parameters.properties.?text == Ok({ type: "string" })
	},
)

expect request_tools.any(
	|tool| {
		valid_schema = tool.name == "read" and has_strict_schema(tool, ["path"])
		valid_schema and tool.parameters.properties.?path == Ok({ type: "string" })
	},
)

expect request_tools.any(
	|tool| {
		valid_schema = tool.name == "write" and has_strict_schema(tool, ["path", "content"])
		valid_path = tool.parameters.properties.?path == Ok({ type: "string" })
		valid_content = tool.parameters.properties.?content == Ok({ type: "string" })
		valid_schema and valid_path and valid_content
	},
)

expect OpenAI.decode(200, "{\"id\":\"resp_test\",\"status\":\"completed\",\"incomplete_details\":null,\"output\":[{\"type\":\"reasoning\",\"summary\":[]},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello \"},{\"type\":\"output_text\",\"text\":\"🦜\"}]}]}".to_utf8()) == Ok([Text("Hello 🦜")])

expect OpenAI.decode(401, "{\"error\":{\"message\":\"Invalid API key\",\"type\":\"invalid_request_error\"}}".to_utf8()) == Err(HttpError(401, "Invalid API key"))

expect OpenAI.decode(502, "Bad Gateway".to_utf8()) == Err(HttpError(502, "Unexpected error response"))

expect OpenAI.decode(200, "not json".to_utf8()) == Err(InvalidResponse)

expect OpenAI.decode(200, [255]) == Err(InvalidUnicode)

expect OpenAI.decode(200, "{\"status\":\"incomplete\",\"output\":[],\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}".to_utf8()) == Err(ResponseNotCompleted({ status: "incomplete", reason: "max_output_tokens" }))

expect OpenAI.decode(200, "{\"status\":\"failed\",\"output\":[],\"incomplete_details\":null}".to_utf8()) == Err(ResponseNotCompleted({ status: "failed", reason: "" }))

expect OpenAI.decode(200, "{\"status\":\"incomplete\",\"output\":[]}".to_utf8()) == Err(ResponseNotCompleted({ status: "incomplete", reason: "" }))

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[]}".to_utf8()) == Ok([])

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"echo\",\"arguments\":\"{\\\"text\\\":\\\"hello\\\"}\"}]}".to_utf8()) == Ok([ToolCall({ call_id: "call_1", name: "echo", arguments: "{\"text\":\"hello\"}" })])

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Checking\"}]},{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"echo\",\"arguments\":\"{}\"},{\"type\":\"function_call\",\"call_id\":\"call_2\",\"name\":\"echo\",\"arguments\":\"{}\"}]}".to_utf8()) == Ok([Text("Checking"), ToolCall({ call_id: "call_1", name: "echo", arguments: "{}" }), ToolCall({ call_id: "call_2", name: "echo", arguments: "{}" })])

expect {
	response = "{\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"opaque\",\"summary\":[]},{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"echo\",\"arguments\":\"{}\"}]}"
	match OpenAI.decode(200, response.to_utf8()) {
		Ok([Reasoning(reasoning), ToolCall(call)]) => {
			items = [Reasoning(reasoning), ToolCall(call)].map(OpenAI.replay_item)
			request = OpenAI.request("key", "model", items.append(OpenAI.tool_output(call.call_id, "echoed")))
			payload : Try(OpenAI.RequestPayload, _)
			payload = Json.parse(Str.from_utf8(request.body) ?? "")
			expected : List(OpenAI.InputItem)
			expected = [
				{ type: "reasoning", id: "rs_1", encrypted_content: "opaque", summary: [] },
				{ type: "function_call", call_id: "call_1", name: "echo", arguments: "{}" },
				{ type: "function_call_output", call_id: "call_1", output: "echoed" },
			]
			match payload {
				Ok(value) => value.input == expected
				Err(_) => False
			}
		}
		_ => False
	}
}

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"name\":\"echo\",\"arguments\":\"{}\"}]}".to_utf8()) == Err(InvalidToolCall)

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"No\"}]}]}".to_utf8()) == Err(Refused)
