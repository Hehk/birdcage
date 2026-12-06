import pf.Runner
import pf.Stderr
import Storage
import Session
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
		match source(call.arguments) {
			Ok(body) => Runner.run!(workspace, identity, body)
			Err(detail) => Ok(detail)
		}
	}

	cleanup! : Storage, Storage.Cleanup => {}
	cleanup! = |storage, item| {
		match remove!(storage, item) {
			Ok({}) => {}
			Err(detail) => Stderr.line!("Cleanup pending for codemode event ${item.event}: ${detail}")
		}
	}

	retry_cleanups! = |storage| match storage.pending_cleanups!() {
		Ok(items) => {
			for item in items {
				Codemode.cleanup!(storage, item)
			}
		}
		Err(error) => Stderr.line!("Could not load pending run cleanups: ${Storage.error_message(error)}")
	}
}

remove! = |storage, item| {
	if !Session.is_session_id(item.session) {
		return Err("Invalid session ID")
	}
	match source(item.arguments) {
		Ok(body) => {
			workspace = "${storage.sessions_directory()}/${item.session}/workspace"
			_ = Runner.cleanup!(workspace, item.identity, body)?
		}
		Err(_) => {} # Invalid source never entered the runner.
	}
	storage.mark_cleaned!(item.event, item.identity).map_err(Storage.error_message)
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
