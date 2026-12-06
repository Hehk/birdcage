# Replay assumes pinned code, fixed input and serial calls. Synced results do not
# repeat I/O. An effect with no synced result may run again after a crash, even
# if it already acted. At-least-once attempts do not guarantee success.
import pf.Process
import OpenAI

Codemode := [].{
	definition = {
		type: "function",
		name: "codemode",
		strict: True,
		description: "Write only the body of Roc main! in source. Birdcage supplies the app, platform, imports and surrounding braces. No Markdown fences. Workspace.read! : Str => Try(Str, Str) reads a UTF-8 relative workspace file (64 KiB maximum). Your final expression must be Try(Str, Str). Example: path = Workspace.read!(\"index.txt\")?\nWorkspace.read!(path.trim())",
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
		if args.source.to_utf8().len() > 16384 {
			return Ok("Error: source exceeds 16 KiB")
		}
		result = Process.run!("python3", ["-I", "-B", "src/core/codemode_runner.py", workspace, identity, Json.to_str(args)]).map_err(|detail| "Codemode runner failed: ${detail}")?
		if result.status != 0 or result.truncated {
			return Err("Codemode runner failed: ${result.output}")
		}
		Ok(result.output)
	}
}
