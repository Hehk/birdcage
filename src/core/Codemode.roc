# Replay assumes pinned code, fixed input and serial calls. Synced results do not
# repeat I/O. An effect with no synced result may run again after a crash, even
# if it already acted. At-least-once attempts do not guarantee success.
import pf.Runner
import WorkspaceEffects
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
		Codemode.execute!(workspace, identity, args.source, |operation| WorkspaceEffects.run!(workspace, operation))
	}

	execute! : Str, Str, Str, (WorkspaceEffects.Operation => Try(Str, Str)) => Try(Str, Str)
	execute! = |workspace, identity, source, dispatch!| {
		if source.trim().is_empty() or source.to_utf8().len() > 16384 {
			return Ok("Error: expected a nonempty main! body of at most 16 KiB")
		}
		{ handle, history } = Runner.open!(workspace, identity, source)?
		result = run_guest!(handle, history, dispatch!)
		Runner.close!(handle)
		result
	}
}

expect {
	encoded = Json.to_str([Codemode.definition])
	decoded : Try(List({ name : Str, strict : Bool, parameters : { additionalProperties : Bool } }), _)
	decoded = Json.parse(encoded)
	decoded == Ok([{ name: "codemode", strict: True, parameters: { additionalProperties: False } }])
}

Wire : { ok ?: Str, err ?: Str }

Row : { tool_result ?: Wire, finish ?: Wire }

Outcome : Try(Str, Str)

History : [Pending(List(Outcome)), Finished(Outcome)]

max_calls : U64
max_calls = 128

max_value_bytes : U64
max_value_bytes = 65536

decode = |wire| match (wire.?ok, wire.?err) {
	(Ok(s), Err(_)) if s.count_utf8_bytes() <= max_value_bytes => Ok(Ok(s))
	(Err(_), Ok(s)) if s.count_utf8_bytes() <= max_value_bytes => Ok(Err(s))
	_ => Err("Invalid journal outcome")
}

wire : Outcome -> Wire
wire = |value| match value {
	Ok(s) => { ok: s }
	Err(s) => { err: s }
}

history_values : Str -> Try(History, Str)
history_values = |history| {
	var $results = []
	if !history.is_empty() {
		lines = history.split_on("\n")
		for line in lines {
			row : Row
			row = Json.parse(line).map_err(|_| "Invalid journal record")?
			match (row.?tool_result, row.?finish) {
				(Ok(item), Err(_)) if $results.len() < max_calls => {
					$results = $results.append(decode(item)?)
				}
				(Err(_), Ok(item)) => {
					if $results.len() + 1 != lines.len() {
						return Err("Record after finish")
					}
					return Ok(Finished(decode(item)?))
				}
				_ => return Err("Invalid journal record")
			}
		}
	}
	Ok(Pending($results))
}

display = |value| match value {
	Ok(text) => bounded(text, 48000)
	Err(text) => "Error: ".concat(bounded(text, 48000))
}

bounded : Str, U64 -> Str
bounded = |text, limit| {
	bytes = text.to_utf8()
	if bytes.len() <= limit {
		return text
	}
	marker = "\n[truncated]"
	var $n = limit - marker.to_utf8().len()
	while $n > 0 {
		match Str.from_utf8(bytes.take_first($n)) {
			Ok(part) => return part.concat(marker)
			Err(_) => {
				$n = $n - 1
			}
		}
	}
	marker
}

run_guest! : U64, Str, (WorkspaceEffects.Operation => Try(Str, Str)) => Try(Str, Str)
run_guest! = |handle, history, dispatch!| {
	results = match history_values(history)? {
		Finished(value) => return Ok(display(value))
		Pending(values) => values
	}
	var $cursor = 0
	while True {
		operation = match Runner.next!(handle)? {
			Read(path) => Read(path)
			Call(payload) => Call(payload)
			Returned(text) => return finish!(handle, $cursor, results.len(), Ok(text))
			Failed(text) => return finish!(handle, $cursor, results.len(), Err(text))
		}
		if $cursor >= max_calls {
			return Err("Too many platform calls")
		}
		value = match results.get($cursor) {
			Ok(saved) => saved
			Err(_) => {
				live = dispatch!(operation).map_ok(|s| bounded(s, max_value_bytes)).map_err(|s| bounded(s, max_value_bytes))
				Runner.append!(handle, Json.to_str({ tool_result: wire(live) }))?
				live
			}
		}
		match value {
			Ok(text) => Runner.reply!(handle, True, text)?
			Err(text) => Runner.reply!(handle, False, text)?
		}
		$cursor = $cursor + 1
	}
}

finish! = |handle, cursor, count, value| {
	if cursor < count {
		return Err("Guest finished before end of history")
	}
	Runner.append!(handle, Json.to_str({ finish: wire(value) }))?
	Ok(display(value))
}
