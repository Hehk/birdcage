import Conversation
import Model
import OpenAI

AgentIO := [].{
	Response : Try(Conversation.Completion, [ContextLengthExceeded(Str), ModelError(Str)])

	request! : Str, Str, List(Conversation.Item) => Response
	request! = |key, tools, input| OpenAI.request_with_usage!(
		key,
		{
			model: Model.active.id,
			input,
			store: False,
			text: { format: { type: "text" } },
			include: ["reasoning.encrypted_content"],
			reasoning: { effort: "medium" },
			tools: [repl_tool(tools)],
		},
	).map_err(model_error)
}

model_error : OpenAI.Error -> [ContextLengthExceeded(Str), ModelError(Str)]
model_error = |error| match error {
	ContextLengthExceeded(detail) => ContextLengthExceeded(detail)
	_ => ModelError(OpenAI.error_message(error))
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

expect model_error(ContextLengthExceeded("request too large")) == ContextLengthExceeded("request too large")
expect model_error(HttpError(400, "unrelated bad request")) == ModelError("OpenAI HTTP 400: unrelated bad request")

expect {
	encoded = Json.to_str([repl_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "repl", strict: True, parameters: { additionalProperties: False } }])
}
