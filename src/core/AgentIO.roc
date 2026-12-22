import AgentSession
import Conversation
import Model
import OpenAI

AgentIO := [].{
	Response : AgentSession.Response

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

model_error : OpenAI.Error -> AgentSession.ModelFailure
model_error = |error| match error {
	ContextLengthExceeded(detail, reasoning_omitted) => ContextLengthExceeded(detail, reasoning_omitted)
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

expect [False, True].all(|omitted| model_error(ContextLengthExceeded("request too large", omitted)) == ContextLengthExceeded("request too large", omitted))
expect model_error(HttpError(400, "unrelated bad request")) == ModelError("OpenAI HTTP 400: unrelated bad request")

expect {
	encoded = Json.to_str([repl_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "repl", strict: True, parameters: { additionalProperties: False } }])
}
