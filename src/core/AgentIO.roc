import AgentTurn
import Codemode
import OpenAI

AgentIO := [].{
	request! = |key, tools, input| OpenAI.request!(
		key,
		{
			model: "gpt-6.2-sol",
			input,
			store: False,
			text: { format: { type: "text" } },
			include: ["reasoning.encrypted_content"],
			reasoning: { effort: "medium" },
			tools: [codemode_tool(tools)],
		},
	)

	run_tool! : Codemode, AgentTurn.Call => Try(Str, Str)
	run_tool! = |runtime, call| {
		result = match codemode_source(call.arguments) {
			Ok(source) => runtime.run!(call.event_id, source)?
			Err(detail) => Err(detail)
		}
		match result {
			Ok(text) => Ok(text)
			Err(detail) => Ok("Error: ${detail}")
		}
	}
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
	{ source } = parsed.map_err(|_| "expected {source: string}")?
	Codemode.validate_source(source)
}

expect {
	encoded = Json.to_str([codemode_tool("Tools")])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "codemode", strict: True, parameters: { additionalProperties: False } }])
}
