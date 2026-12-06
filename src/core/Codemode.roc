import pf.Runner
import CodemodeToolsGen
import OpenAI

Codemode := [].{
	definition : { type : Str, name : Str, strict : Bool, description : Str, parameters : { type : Str, properties : { source : { type : Str } }, required : List(Str), additionalProperties : Bool } }
	definition = {
		type: "function",
		name: "codemode",
		strict: True,
		description: "Write only the body of Roc main! in source. Birdcage supplies the app, platform, imports and braces. No Markdown fences. Your platform\n\n```roc\n${CodemodeToolsGen.tool}```",
		parameters: { type: "object", properties: { source: { type: "string" } }, required: ["source"], additionalProperties: False },
	}

	run! : Str, Str, OpenAI.ToolCall => Try(Str, Str)
	run! = |workspace, identity, call| {
		if call.name != "codemode" {
			return Err("Unknown tool: ${call.name}")
		}
		parsed : Try({ source : Str }, _)
		parsed = Json.parse(call.arguments)
		args = match parsed {
			Ok(record) => record
			Err(_) => return Ok("Error: expected {source: string}")
		}
		if args.source.trim().is_empty() or args.source.to_utf8().len() > 16384 {
			return Ok("Error: expected a nonempty main! body of at most 16 KiB")
		}
		Runner.run!(workspace, identity, args.source)
	}
}

expect {
	encoded = Json.to_str([Codemode.definition])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "codemode", strict: True, parameters: { additionalProperties: False } }])
}
