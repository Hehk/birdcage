import pf.Http
import Conversation

OpenAI := [].{
	Error : [TransportError(Http.SendError), HttpError(U16, Str), InvalidUnicode, InvalidResponse, ResponseNotCompleted({ status : Str, reason : Str }), MissingContent, MissingText, Refused, InvalidToolCall, InvalidReasoning]
	SummaryPart : { type : Str, text : Str }
	Output : { type : Str, content ?: List({ type : Str, text ?: Str }), call_id ?: Str, name ?: Str, arguments ?: Str, id ?: Str, summary ?: List(SummaryPart), encrypted_content ?: Str }
	ReasoningItem : { id : Str, encrypted_content : Str, summary : List(SummaryPart) }
	Response : { status : Str, output : List(Output) }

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

	TextFormat(schema) : { format : { type : Str, name : Str, strict : Bool, schema : schema } }

	RequestOptions(text, tools) : {
		model : Str,
		input : List(Conversation.Item),
		store : Bool,
		text ?: text,
		tools ?: tools,
		include ?: List(Str),
		reasoning ?: { effort : Str },
	}

	request! : Str, RequestOptions(text, tools) => Try(Conversation.Block, Error) where [text.Json.Encodable([]), tools.Json.Encodable([])]
	request! = |openai_api_key, options| {
		http_response = Http.send!(build_request(openai_api_key, options)?).map_err(|error| TransportError(error))?
		decode(http_response.status, http_response.body)
	}

	decode : U16, List(U8) -> Try(Conversation.Block, Error)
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
		var $replies : Conversation.Block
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
						$replies = $replies.append(Reasoning(Json.to_str({ id, encrypted_content, summary: output.?summary ?? [] })))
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
		TransportError(detail) => "OpenAI request failed: ${Str.inspect(detail)}"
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
		InvalidReasoning => "Invalid saved OpenAI reasoning item"
	}
}

input_items : List(Conversation.Item) -> Try(List(OpenAI.InputItem), OpenAI.Error)
input_items = |history| {
	var $input : List(OpenAI.InputItem)
	var $input = []
	for item in history {
		encoded : OpenAI.InputItem
		encoded = match item {
			Message({ role, content }) => { type: "message", role, content }
			Assistant(content) => { type: "message", role: "assistant", content }
			Failure(detail) => { type: "message", role: "assistant", content: Json.to_str({ turn_failed: detail }) }
			Call({ call_id, name, arguments }) => { type: "function_call", call_id, name, arguments }
			ToolResult({ call_id, output }) => { type: "function_call_output", call_id, output }
			Reasoning(data) => {
				parsed : Try(OpenAI.ReasoningItem, _)
				parsed = Json.parse(data)
				{ id, encrypted_content, summary } = parsed.map_err(|_| InvalidReasoning)?
				{ type: "reasoning", id, encrypted_content, summary }
			}
		}
		$input = $input.append(encoded)
	}
	Ok($input)
}

build_request : Str, OpenAI.RequestOptions(text, tools) -> Try(Http.Request, OpenAI.Error) where [text.Json.Encodable([]), tools.Json.Encodable([])]
build_request = |openai_api_key, options| {
	fields = [json_field("model", options.model), json_field("input", input_items(options.input)?), json_field("store", options.store)]
		.concat(optional_field("text", options.?text))
		.concat(optional_field("tools", options.?tools))
		.concat(optional_field("include", options.?include))
		.concat(optional_field("reasoning", options.?reasoning))
	body = "{".concat(Str.join_with(fields, ",")).concat("}")
	Ok({
		method: "POST",
		url: "https://api.openai.com/v1/responses",
		headers: [
			{ name: "Authorization", value: "Bearer ${openai_api_key}" },
			{ name: "Content-Type", value: "application/json" },
		],
		body: body.to_utf8(),
		timeout_ms: 60000,
	})
}

json_field : Str, a -> Str where [a.Json.Encodable([])]
json_field = |name, value| "${Json.to_str(name)}:${Json.to_str(value)}"

optional_field : Str, Try(a, [MissingField]) -> List(Str) where [a.Json.Encodable([])]
optional_field = |name, field| match field {
	Ok(value) => [json_field(name, value)]
	Err(MissingField) => []
}

expect {
	input = [Message({ role: "user", content: "Hello \"world\"" })]
	options : OpenAI.RequestOptions({}, {})
	options = { model: "test-model", input, store: False }
	request = build_request("test-key", options) ?? {
		crash "invalid message"
	}
	body : Try({ model : Str, input : List(OpenAI.InputItem), store : Bool, key ?: Str }, _)
	body = Json.parse(Str.from_utf8(request.body) ?? "")
	body_matches = match body {
		Ok(value) => value.model == options.model and value.input == [{ type: "message", role: "user", content: "Hello \"world\"" }] and value.store == options.store and value.?key == Err(MissingField)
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
	request = build_request("fixture-key", options) ?? {
		crash "invalid options"
	}
	body : Try({ text : { format : { type : Str } }, tools : List({ name : Str }) }, _)
	body = Json.parse(Str.from_utf8(request.body) ?? "")
	body == Ok({ text: { format: { type: "json_schema" } }, tools: [{ name: "fixture" }] })
}

expect OpenAI.decode(200, "{\"id\":\"resp_test\",\"status\":\"completed\",\"incomplete_details\":null,\"output\":[{\"type\":\"reasoning\",\"summary\":[]},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello \"},{\"type\":\"output_text\",\"text\":\"🦜\"}]}]}".to_utf8()) == Ok([Text("Hello 🦜")])

expect OpenAI.decode(401, "{\"error\":{\"message\":\"Invalid API key\",\"type\":\"invalid_request_error\"}}".to_utf8()) == Err(HttpError(401, "Invalid API key"))

expect OpenAI.decode(502, "Bad Gateway".to_utf8()) == Err(HttpError(502, "Unexpected error response"))

expect OpenAI.decode(200, "not json".to_utf8()) == Err(InvalidResponse)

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
			input = input_items([Reasoning(reasoning), Assistant("Checking"), Call(call), ToolResult({ call_id: call.call_id, output: "file contents" })])
			expected : List(OpenAI.InputItem)
			expected = [
				{ type: "reasoning", id: "rs_1", encrypted_content: "opaque", summary: [] },
				{ type: "message", role: "assistant", content: "Checking" },
				{ type: "function_call", call_id: "call_1", name: "read", arguments: "{}" },
				{ type: "function_call_output", call_id: "call_1", output: "file contents" },
			]
			input == Ok(expected)
		}
		_ => False
	}
}

expect input_items([Reasoning("{}")]) == Err(InvalidReasoning)

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"name\":\"read\",\"arguments\":\"{}\"}]}".to_utf8()) == Err(InvalidToolCall)

expect OpenAI.decode(200, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"No\"}]}]}".to_utf8()) == Err(Refused)
