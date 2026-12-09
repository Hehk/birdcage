import pf.File
import pf.Workspace
import CodemodeToolsGen
import CodemodeEval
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
		match source(call.arguments) {
			Ok(body) => run_wasm!(workspace, identity, body)
			Err(detail) => Ok(detail)
		}
	}
}

run_wasm! = |workspace, identity, body| {
	id = U64.from_str(identity).map_err(|_| "Invalid codemode event ID")?
	if id == 0 {
		return Err("Invalid codemode event ID")
	}
	directory = "${workspace}/../.codemode-wasm/${id.to_str()}"
	_ = File.create_dir_all!(directory).map_err(|error| "Create codemode directory: ${error.detail}")?
	outcome = CodemodeEval.run_pinned!(
		directory,
		body,
		|tool| match tool {
			Read({ path }) => Ok(Workspace.read!(workspace, path))
			Write({ path, content }) => Ok(Workspace.write!(workspace, path, content))
			Edit({ path, oldText, newText }) => Ok(Workspace.edit!(workspace, path, oldText, newText))
			Bash(command) => Ok(Workspace.bash!(workspace, command))
		},
	)?
	match outcome {
		Ok(text) => Ok(text)
		Err(detail) => Ok("Error: ${detail}")
	}
}

source = |arguments| {
	parsed : Try({ source : Str }, _)
	parsed = Json.parse(arguments)
	args = parsed.map_err(|_| "Error: expected {source: string}")?
	if args.source.trim().is_empty() or args.source.to_utf8().len() > 16384 {
		return Err("Error: expected a nonempty main! body of at most 16 KiB")
	}
	Ok(args.source)
}

expect {
	encoded = Json.to_str([Codemode.definition])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "codemode", strict: True, parameters: { additionalProperties: False } }])
}
