# Replay assumes pinned code, fixed input and serial calls. Synced results do not
# repeat I/O. An effect with no synced result may run again after a crash, even
# if it already acted. At-least-once attempts do not guarantee success.
import pf.Runner
import pf.File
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
		Codemode.execute!(workspace, identity, args.source, |path| File.read_beneath!(workspace, path).map_err(|error| error.detail))
	}

	execute! : Str, Str, Str, (Str => Try(Str, Str)) => Try(Str, Str)
	execute! = |workspace, identity, source, read!| {
		if source.trim().is_empty() or source.to_utf8().len() > 16384 {
			return Ok("Error: expected a nonempty main! body of at most 16 KiB")
		}
		{ handle, history } = Runner.open!(workspace, identity, source)?
		result = run_guest!(handle, history, read!)
		Runner.close!(handle)
		result
	}
}

Wire : { ok ?: Str, err ?: Str }

Row : { tool_result ?: Wire, finish ?: Wire }

Value : [Success(Str), Failure(Str)]

decode = |wire| match (wire.?ok, wire.?err) {
	(Ok(s), Err(_)) if s.to_utf8().len() <= 65536 => Ok(Success(s))
	(Err(_), Ok(s)) if s.to_utf8().len() <= 65536 => Ok(Failure(s))
	_ => Err("Invalid journal outcome")
}

wire : Value -> Wire
wire = |value| match value {
	Success(s) => { ok: s }
	Failure(s) => { err: s }
}

history_values : Str -> Try({ results : List(Value), finish : List(Value) }, Str)
history_values = |history| {
	var $results = []
	var $finish = []
	if !history.is_empty() {
		for line in history.split_on("\n") {
			row : Row
			row = Json.parse(line).map_err(|_| "Invalid journal record")?
			if !$finish.is_empty() {
				return Err("Record after finish")
			}
			match (row.?tool_result, row.?finish) {
				(Ok(item), Err(_)) if $results.len() < 128 => {
					$results = $results.append(decode(item)?)
				}
				(Err(_), Ok(item)) => {
					$finish = [decode(item)?]
				}
				_ => return Err("Invalid journal record")
			}
		}
	}
	Ok({ results: $results, finish: $finish })
}

display = |value| {
	{ prefix, text } = match value {
		Success(s) => { prefix: "", text: s }
		Failure(s) => { prefix: "Error: ", text: s }
	}
	bytes = text.to_utf8()
	if bytes.len() <= 48000 {
		return prefix.concat(text)
	}
	var $n = 48000
	while $n > 47996 {
		match Str.from_utf8(bytes.take_first($n)) {
			Ok(part) => return prefix.concat(part).concat("\n[truncated]")
			Err(_) => {
				$n = $n - 1
			}
		}
	}
	prefix.concat("[truncated]")
}

run_guest! : U64, Str, (Str => Try(Str, Str)) => Try(Str, Str)
run_guest! = |handle, history, read!| {
	{ results, finish } = history_values(history)?
	match finish {
		[value] => return Ok(display(value))
		_ => {}
	}
	var $cursor = 0
	while True {
		frame = Runner.next!(handle)?
		if frame.kind == "read" {
			if $cursor >= 128 {
				return Err("Too many platform calls")
			}
			value = match results.get($cursor) {
				Ok(saved) => saved
				Err(_) => {
					live = match read!(frame.value) {
						Ok(text) => Success(text)
						Err(text) => Failure(text)
					}
					Runner.append!(handle, Json.to_str({ tool_result: wire(live) }))?
					live
				}
			}
			match value {
				Success(text) => Runner.reply!(handle, True, text)?
				Failure(text) => Runner.reply!(handle, False, text)?
			}
			$cursor = $cursor + 1
		} else {
			if $cursor < results.len() {
				return Err("Guest finished before end of history")
			}
			value = if frame.kind == "ok" {
				Success(frame.value)
			} else {
				Failure(frame.value)
			}
			Runner.append!(handle, Json.to_str({ finish: wire(value) }))?
			return Ok(display(value))
		}
	}
}
