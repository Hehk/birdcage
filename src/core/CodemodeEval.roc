import pf.File
import pf.Wasm
import wire.ToolRequest

CodemodeEval := [].{
	Outcome : Try(Str, Str)
	RunError : [CompilationFailure(Str), RunFailure(Str)]

	# The caller provides a per-run directory and serializes access to it.
	run_pinned! : Str, Str, (ToolRequest.Request => Try(Outcome, Str)) => Try(Outcome, RunError)
	run_pinned! = |directory, source, dispatch!| {
		journal = "${directory}/codemode.jsonl"
		artifact = "${directory}/codemode.wasm"
		bundle = match File.read_synced_bytes!(artifact, 1024 * 1024) {
			Ok(saved) => saved
			Err({ kind: NotFound, .. }) => pin!(artifact, journal, source)?
			Err(error) => return Err(RunFailure("Read Wasm bundle: ${error.detail}"))
		}
		CodemodeEval.run_file!(bundle, journal, dispatch!).map_err(|detail| RunFailure(detail))
	}

	# The caller serializes access to the journal and supplies the same bundle on replay.
	run_file! : List(U8), Str, (ToolRequest.Request => Try(Outcome, Str)) => Try(Outcome, Str)
	run_file! = |bundle, path, dispatch!| {
		bytes = match File.read_synced_bytes!(path, journal_limit) {
			Ok(saved) => saved
			Err({ kind: NotFound, .. }) => {
				_ = append_file!(path, "")?
				[]
			}
			Err(error) => return Err("Read journal: ${error.detail}")
		}
		{ retained, recorded } = recover_history(bytes)?
		if retained < bytes.len() {
			_ = File.shrink_synced!(path, retained).map_err(|error| "Trim journal tail: ${error.detail}")?
		}
		eval!(
			bundle,
			recorded.len(),
			|index, tool| {
				match recorded.get(index) {
					Ok(outcome) => Ok(outcome)
					Err(_) => {
						outcome = dispatch!(tool)?
						_ = append_file!(path, encode_line(outcome))?
						Ok(outcome)
					}
				}
			},
		)
	}
}

journal_limit : U64
journal_limit = 8 * 1024 * 1024

pin! : Str, Str, Str => Try(List(U8), CodemodeEval.RunError)
pin! = |artifact, journal, source| {
	match File.read_synced_bytes!(journal, journal_limit) {
		Err({ kind: NotFound, .. }) => {
			bundle = Wasm.compile!(source).map_err(
				|error| match error {
					CompilationFailure(detail) => CompilationFailure(detail)
					CompilerUnavailable(detail) => RunFailure(detail)
				},
			)?
			_ = File.create_synced!(artifact, bundle).map_err(|error| RunFailure("Pin Wasm bundle: ${error.detail}"))?
			Ok(bundle)
		}
		Ok(_) => Err(RunFailure("Journal exists without its Wasm bundle"))
		Err(error) => Err(RunFailure("Read journal: ${error.detail}"))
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

recover_history : List(U8) -> Try({ retained : U64, recorded : List(CodemodeEval.Outcome) }, Str)
recover_history = |bytes| {
	var $end = bytes.len()
	while $end > 0 {
		if bytes.get($end - 1) == Ok(10) {
			break
		}
		$end = $end - 1
	}
	# The partial line may end inside a UTF-8 character.
	history = Str.from_utf8(bytes.take_first($end)).map_err(|_| "Invalid UTF-8 in journal")?
	recorded = parse_history(history)?
	Ok({ retained: $end, recorded })
}

parse_history : Str -> Try(List(CodemodeEval.Outcome), Str)
parse_history = |history| {
	if history.is_empty() {
		return Ok([])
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
expect recover_history("{}".to_utf8()) == Ok({ retained: 0, recorded: [] })
expect {
	prefix = encode_line(Ok("saved")).to_utf8()
	recover_history(prefix.concat([123, 34, 0xe9])) == Ok({ retained: prefix.len(), recorded: [Ok("saved")] })
}
expect recover_history("{}\npartial".to_utf8()) == Err("Invalid journal line")
expect recover_history([0xe9, 10]) == Err("Invalid UTF-8 in journal")
expect parse_history("{}\n") == Err("Invalid journal line")
expect parse_history("${encode_line(Ok("a"))}\n") == Err("Invalid journal line")
