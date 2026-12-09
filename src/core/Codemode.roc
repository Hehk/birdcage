import pf.File
import pf.Sandbox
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
	_ = File.create_dir_all_synced!(directory).map_err(|error| "Create codemode directory: ${error.detail}")?
	outcome = CodemodeEval.run_pinned!(
		directory,
		body,
		|tool| Ok(dispatch!(workspace, tool)),
	)
	match outcome {
		Ok(Ok(text)) => Ok(text)
		Ok(Err(detail)) => Ok("Error: ${detail}")
		Err(CompilationFailure(detail)) => Ok("Error: ${detail}")
		Err(RunFailure(detail)) => Err(detail)
	}
}

dispatch! = |workspace, tool| match tool {
	Read({ path }) => File.read_beneath!(workspace, path, 16384)
	Write({ path, content }) => {
		File.replace_beneath!(workspace, path, content)?
		Ok("Wrote ${path}")
	}
	Edit({ path, oldText, newText }) => {
		contents = File.read_beneath!(workspace, path, 65536)?
		updated = replace_unique(contents, oldText, newText)?
		File.replace_beneath!(workspace, path, updated)?
		Ok("Edited ${path}")
	}
	Bash(command) => {
		# Reserve room for the exit status and truncation marker in the Wasm reply.
		{ status, output, truncated } = Sandbox.bash!(workspace, command, 16384 - 64)?
		suffix = if truncated {
			"\n[output truncated]"
		} else {
			""
		}
		Ok("exit status: ${status.to_str()}\n${output}${suffix}")
	}
}

replace_unique = |contents, old, new| {
	if old.is_empty() {
		return Err("oldText must not be empty")
	}
	match contents.split_on(old) {
		[before, after] => {
			# split_on finds non-overlapping matches. Check for overlaps as well.
			bytes = old.to_utf8()
			lead = bytes.get(0) ?? 0
			width = if lead < 0x80 {
				1
			} else if lead < 0xe0 {
				2
			} else if lead < 0xf0 {
				3
			} else {
				4
			}
			suffix = Str.from_utf8(bytes.drop_first(width)) ?? ""
			if suffix.concat(after).contains(old) {
				Err("oldText matches more than once")
			} else {
				Ok(before.concat(new).concat(after))
			}
		}
		[_] => Err("oldText not found")
		_ => Err("oldText matches more than once")
	}
}

expect replace_unique("before\n雪\nafter", "雪", "rain") == Ok("before\nrain\nafter")
expect replace_unique("雪雪雪", "雪雪", "x") == Err("oldText matches more than once")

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
