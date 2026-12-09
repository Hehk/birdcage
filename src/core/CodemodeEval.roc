import pf.File
import pf.Wasm
import wire.ToolRequest

CodemodeEval := [].{
	Outcome : Try(Str, Str)

	# Only a known tool outcome is sent back to the guest. A dispatch or journal
	# failure stops the invocation instead of masquerading as a tool error.
	run! : List(U8), (ToolRequest.Request => Try(Outcome, Str)) => Try(Outcome, Str)
	run! = |bundle, resolve!| {
		eval!(bundle, 0, |_index, tool| resolve!(tool))
	}

	# The caller provides a per-run directory and serializes access to it.
	run_pinned! : Str, Str, (ToolRequest.Request => Try(Outcome, Str)) => Try(Outcome, Str)
	run_pinned! = |directory, source, dispatch!| {
		journal = "${directory}/codemode.jsonl"
		artifact = "${directory}/codemode.wasm"
		bundle = match File.read_synced_bytes!(artifact, 1024 * 1024) {
			Ok(saved) => saved
			Err({ kind: NotFound, .. }) => pin!(artifact, journal, source)?
			Err(error) => return Err("Read Wasm bundle: ${error.detail}")
		}
		CodemodeEval.run_file!(bundle, journal, dispatch!)
	}

	# The caller serializes access to the journal and supplies the same bundle on replay.
	run_file! : List(U8), Str, (ToolRequest.Request => Try(Outcome, Str)) => Try(Outcome, Str)
	run_file! = |bundle, path, dispatch!| {
		history = match File.read_synced_text!(path, journal_limit) {
			Ok(text) => text
			Err({ kind: NotFound, .. }) => {
				_ = append_file!(path, "")?
				""
			}
			Err(error) => return Err("Read journal: ${error.detail}")
		}
		CodemodeEval.run_journaled!(bundle, history, |line| append_file!(path, line), dispatch!)
	}

	# The caller owns the journal and supplies the same pinned bundle on replay.
	# append_synced! must sync the entire line before acknowledging it.
	run_journaled! : List(U8), Str, (Str => Try({}, Str)), (ToolRequest.Request => Try(Outcome, Str)) => Try(Outcome, Str)
	run_journaled! = |bundle, history, append_synced!, dispatch!| {
		recorded = parse_history(history)?
		eval!(
			bundle,
			recorded.len(),
			|index, tool| {
				match recorded.get(index) {
					Ok(outcome) => Ok(outcome)
					Err(_) => {
						outcome = dispatch!(tool)?
						_ = append_synced!(encode_line(outcome))?
						Ok(outcome)
					}
				}
			},
		)
	}
}

journal_limit : U64
journal_limit = 8 * 1024 * 1024

pin! = |artifact, journal, source| {
	match File.read_synced_text!(journal, journal_limit) {
		Err({ kind: NotFound, .. }) => {
			bundle = Wasm.compile!(source)?
			_ = File.create_synced!(artifact, bundle).map_err(|error| "Pin Wasm bundle: ${error.detail}")?
			Ok(bundle)
		}
		Ok(_) => Err("Journal exists without its Wasm bundle")
		Err(error) => Err("Read journal: ${error.detail}")
	}
}

append_file! = |path, line| {
	File.append_synced!(path, line, journal_limit).map_err(|error| "Append journal: ${error.detail}")
}

eval! = |bundle, replay_count, resolve!| {
	var $index = 0.U64
	var $step = Wasm.eval!(bundle)?
	while True {
		match $step {
			Done(outcome) => {
				if $index < replay_count {
					return Err("Guest finished before consuming the journal")
				}
				return Ok(outcome)
			}
			Next({ request, resume }) => {
				reply = match resolve_request!(request, $index, resolve!) {
					Ok(outcome) => outcome
					Err(detail) => {
						_ = Wasm.cancel!(resume)
						return Err(detail)
					}
				}
				$step = Wasm.resume!(resume, reply)?
				$index = $index + 1
			}
		}
	}
}

resolve_request! = |request, index, resolve!| {
	tool = ToolRequest.decode(request)?
	resolve!(index, tool)
}

parse_history : Str -> Try(List(CodemodeEval.Outcome), Str)
parse_history = |history| {
	if history.is_empty() {
		return Ok([])
	}
	# Do not silently treat a partial write as a missing effect.
	if !history.ends_with("\n") {
		return Err("Incomplete journal line")
	}
	lines = history.split_on("\n")
	var $index = 0.U64
	var $outcomes = []
	while $index + 1 < lines.len() {
		line = lines.get($index).map_err(|_| "Invalid journal line")?
		row : Try({ v : U8, ok : Bool, text : Str }, _)
		row = Json.parse(line)
		outcome = match row {
			Ok({ v: 1, ok: True, text }) => Ok(text)
			Ok({ v: 1, ok: False, text }) => Err(text)
			_ => return Err("Invalid journal line")
		}
		$outcomes = $outcomes.append(outcome)
		$index = $index + 1
	}
	Ok($outcomes)
}

encode_line : CodemodeEval.Outcome -> Str
encode_line = |outcome| {
	row : { v : U8, ok : Bool, text : Str }
	row = match outcome {
		Ok(text) => { v: 1.U8, ok: True, text }
		Err(text) => { v: 1.U8, ok: False, text }
	}
	"${Json.to_str(row)}\n"
}

expect parse_history("${encode_line(Ok("a\nb"))}${encode_line(Err("missing"))}") == Ok([Ok("a\nb"), Err("missing")])
expect parse_history("{}") == Err("Incomplete journal line")
expect parse_history("{}\n") == Err("Invalid journal line")
expect parse_history("${encode_line(Ok("a"))}\n") == Err("Invalid journal line")
