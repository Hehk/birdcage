import pf.Http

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
		{ source } = parsed.map_err(|_| "Error: expected {source: string}")?
		if source.trim().is_empty() or source.to_utf8().len() > 16384 {
			return Err("Error: expected a nonempty main! body of at most 16 KiB")
		}
		Ok(source)
	}

	tool_output : Str, Str -> InputItem
	tool_output = |call_id, output| { type: "function_call_output", call_id, output }

	TextFormat(schema) : { format : { type : Str, name : Str, strict : Bool, schema : schema } }

	RequestOptions(text, tools) : {
		model : Str,
		input : List(InputItem),
		store : Bool,
		text ?: text,
		tools ?: tools,
		include ?: List(Str),
		reasoning ?: { effort : Str },
	}

	request! : Str, RequestOptions(text, tools) => Try(List(Reply), Error) where [text.Json.Encodable([]), tools.Json.Encodable([])]
	request! = |openai_api_key, options| {
		http_response = Http.send!(build_request(openai_api_key, options)).map_err(|error| TransportError(error))?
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
	error_message : Error -> Str
	error_message = |error| match error {
		TransportError(detail) => "OpenAI request failed: ${detail}"
		HttpError(status, detail) => "OpenAI HTTP ${Str.inspect(status)}: ${detail}"
		InvalidUnicode => "OpenAI returned invalid UTF-8"
		InvalidResponse => "OpenAI returned an invalid response"
		ResponseNotCompleted(details) => {
			summary = "OpenAI response was not completed: ${details.status}"
			if details.reason.is_empty() {
				summary
			} else {
				"${summary} (${details.reason})"
			}
		}
		MissingContent => "OpenAI message has no content"
		MissingText => "OpenAI text output has no text"
		Refused => "OpenAI refused the request"
		InvalidToolCall => "OpenAI returned an invalid tool call"
	}
}

build_request : Str, OpenAI.RequestOptions(text, tools) -> Http.Request where [text.Json.Encodable([]), tools.Json.Encodable([])]
build_request = |openai_api_key, options| {
	fields = [json_field("model", options.model), json_field("input", options.input), json_field("store", options.store)]
		.concat(optional_field("text", options.?text))
		.concat(optional_field("tools", options.?tools))
		.concat(optional_field("include", options.?include))
		.concat(optional_field("reasoning", options.?reasoning))
	body = "{".concat(Str.join_with(fields, ",")).concat("}")
	{
		method: "POST",
		url: "https://api.openai.com/v1/responses",
		headers: [
			{ name: "Authorization", value: "Bearer ${openai_api_key}" },
			{ name: "Content-Type", value: "application/json" },
		],
		body: body.to_utf8(),
		timeout_ms: 60000,
	}
}

json_field : Str, a -> Str where [a.Json.Encodable([])]
json_field = |name, value| "${Json.to_str(name)}:${Json.to_str(value)}"

optional_field : Str, Try(a, [MissingField]) -> List(Str) where [a.Json.Encodable([])]
optional_field = |name, field| match field {
	Ok(value) => [json_field(name, value)]
	Err(MissingField) => []
}

expect {
	input = [OpenAI.message_item({ role: "user", content: "Hello \"world\"" })]
	options : OpenAI.RequestOptions({}, {})
	options = { model: "test-model", input, store: False }
	request = build_request("test-key", options)
	body : Try({ model : Str, input : List(OpenAI.InputItem), store : Bool, key ?: Str }, _)
	body = Json.parse(Str.from_utf8(request.body) ?? "")
	body_matches = match body {
		Ok(value) => value.model == options.model and value.input == input and value.store == options.store and value.?key == Err(MissingField)
		Err(_) => False
	}
	request.method == "POST" and
		request.url == "https://api.openai.com/v1/responses" and
			request.headers == [
				{ name: "Authorization", value: "Bearer test-key" },
				{ name: "Content-Type", value: "application/json" },
			] and
				body_matches
}

expect {
	options : OpenAI.RequestOptions({ format : { type : Str } }, List({ name : Str }))
	options = {
		model: "fixture-model",
		input: [],
		store: False,
		text: { format: { type: "json_schema" } },
		tools: [{ name: "fixture" }],
	}
	body : Try({ text : { format : { type : Str } }, tools : List({ name : Str }) }, _)
	body = Json.parse(Str.from_utf8(build_request("fixture-key", options).body) ?? "")
	body == Ok({ text: { format: { type: "json_schema" } }, tools: [{ name: "fixture" }] })
}

expect OpenAI.decode(200, "{\"id\":\"resp_test\",\"status\":\"completed\",\"incomplete_details\":null,\"output\":[{\"type\":\"reasoning\",\"summary\":[]},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello \"},{\"type\":\"output_text\",\"text\":\"🦜\"}]}]}".to_utf8()) == Ok([Text("Hello 🦜")])

expect OpenAI.decode(401, "{\"error\":{\"message\":\"Invalid API key\",\"type\":\"invalid_request_error\"}}".to_utf8()) == Err(HttpError(401, "Invalid API key"))

expect OpenAI.decode(502, "Bad Gateway".to_utf8()) == Err(HttpError(502, "Unexpected error response"))

expect OpenAI.decode(200, "not json".to_utf8()) == Err(InvalidResponse)

expect OpenAI.codemode_source(Json.to_str({ source: "  Ok(\"雪\")\n" })) == Ok("  Ok(\"雪\")\n")
expect OpenAI.codemode_source("{}").is_err() and OpenAI.codemode_source("{\"source\":\" \"}").is_err()
expect {
	encoded = Json.to_str([OpenAI.codemode_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "codemode", strict: True, parameters: { additionalProperties: False } }])
}

expect OpenAI.decode(200, [255]) == Err(InvalidUnicode)

expect OpenAI.decode(200, "{\"status\":\"incomplete\",\"output\":[],\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}".to_utf8()) == Err(ResponseNotCompleted({ status: "incomplete", reason: "max_output_tokens" }))

expect OpenAI.decode(200, "{\"status\":\"failed\",\"output\":[],\"incomplete_details\":null}".to_utf8()) == Err(ResponseNotCompleted({ status: "failed", reason: "" }))

expect OpenAI.decode(200, "{\"status\":\"incomplete\",\"output\":[]}".to_utf8()) == Err(ResponseNotCompleted({ status: "incomplete", reason: "" }))

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[]}".to_utf8()) == Ok([])

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"notes.txt\\\"}\"}]}".to_utf8()) == Ok([ToolCall({ call_id: "call_1", name: "read", arguments: "{\"path\":\"notes.txt\"}" })])

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Checking\"}]},{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read\",\"arguments\":\"{}\"},{\"type\":\"function_call\",\"call_id\":\"call_2\",\"name\":\"read\",\"arguments\":\"{}\"}]}".to_utf8()) == Ok([Text("Checking"), ToolCall({ call_id: "call_1", name: "read", arguments: "{}" }), ToolCall({ call_id: "call_2", name: "read", arguments: "{}" })])

expect {
	response = "{\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"opaque\",\"summary\":[]},{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read\",\"arguments\":\"{}\"}]}"
	match OpenAI.decode(200, response.to_utf8()) {
		Ok([Reasoning(reasoning), ToolCall(call)]) => {
			items = [Reasoning(reasoning), ToolCall(call)].map(OpenAI.replay_item)
			input = items.append(OpenAI.tool_output(call.call_id, "file contents"))
			expected : List(OpenAI.InputItem)
			expected = [
				{ type: "reasoning", id: "rs_1", encrypted_content: "opaque", summary: [] },
				{ type: "function_call", call_id: "call_1", name: "read", arguments: "{}" },
				{ type: "function_call_output", call_id: "call_1", output: "file contents" },
			]
			input == expected
		}
		_ => False
	}
}

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"name\":\"read\",\"arguments\":\"{}\"}]}".to_utf8()) == Err(InvalidToolCall)

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"No\"}]}]}".to_utf8()) == Err(Refused)
