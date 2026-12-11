import pf.File
import pf.Wasm
import pf.Sandbox
import wire.ToolRequest
import Storage
import Uuid

Codemode := { agent : [Worker(Str, (Str => Try({}, Str))), Router(Str, (Str => Try({}, Str)))], session : Str, workspace : Str, storage : Storage }.{
	Outcome : Try(Str, Str)
	RunError : [CompilationFailure(Str), RunFailure(Str)]

	dispatch! : Codemode, ToolRequest.Request => Try(Str, Str)
	dispatch! = |Codemode.{ workspace, storage, agent, .. }, request| {
		source_message = match agent {
			Router(id, _) => Ok(id)
			Worker(_, _) => Err("Missing router source message")
		}
		match request {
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
			SessionsList => storage.search_sessions!("").map_ok(bounded_rows).map_err(Storage.error_message)
			SessionsSearch(query) => storage.search_sessions!(query).map_ok(bounded_rows).map_err(Storage.error_message)
			SessionsRead(id, offset, count) => if count == 0 or count > 20 {
				Err("Expected a turn count from 1 to 20")
			} else {
				storage.read_turns!(id, offset, count).map_ok(bounded_rows).map_err(Storage.error_message)
			}
			SendSummary(summary) => match agent {
				Worker(id, _) => storage.queue_summary!(id, summary).map_err(Storage.error_message)
				Router(_, _) => Err("Only workers can send summaries")
			}
			CreateSession(text) => {
				source = source_message?
				id = Uuid.v4!().map_err(|RandomFailure(detail)| detail)?
				_ = storage.create_worker!(source, id, text).map_err(Storage.error_message)?
				Ok(id)
			}
			SendToSession(id, text) => {
				_ = storage.send_input!(source_message?, id, "", text).map_err(Storage.error_message)?
				Ok(id)
			}
			CorrectSession(id, turn, text) => {
				if turn.trim().is_empty() {
					return Err("Expected an active turn ID")
				}
				_ = storage.send_input!(source_message?, id, turn, text).map_err(Storage.error_message)?
				Ok(id)
			}
		}
	}

	# Replay a synced outcome; retry an effect if it has no synced outcome.
	run! : Codemode, Str, Str => Try(Outcome, Str)
	run! = |runtime, event_id, source| {
		Codemode.{ agent, session, .. } = runtime
		if !event_id.split_on("-").all(|part| (U64.from_str(part) ?? 0) > 0) {
			return Err("Invalid codemode event ID")
		}
		hash = Wasm.source_hash!(source)
		directory = "${session}/codemode/${event_id}-${hash}"
		File.create_dir_all_synced!(directory).map_err(|e| "Create codemode directory: ${e.detail}")?
		journal = "${directory}/codemode.jsonl"
		artifact = "${directory}/codemode.wasm"
		bundle = match File.read_synced_bytes!(artifact, 1024 * 1024) {
			Ok(saved) => saved
			Err({ kind: NotFound, .. }) => match pin!(
				match agent {
					Router(_, _) => Router
					Worker(_, _) => Worker
				},
				artifact,
				journal,
				source,
			) {
				Ok(bytes) => bytes
				Err(CompilationFailure(detail)) => return Ok(Err(detail))
				Err(RunFailure(detail)) => return Err(detail)
			}
			Err(error) => return Err("Read Wasm bundle: ${error.detail}")
		}
		recorded = load_journal!(journal)?
		var $index = 0.U64
		var $step = Wasm.eval!(bundle)?
		while True {
			match $step {
				Done(outcome) => {
					if $index < recorded.len() {
						return Err("Guest finished before consuming the journal")
					}
					return Ok(outcome)
				}
				Next({ request, resume }) => {
					reply = match resolve!(request, recorded.get($index), journal, runtime) {
						Ok(value) => value
						Err(detail) => {
							_ = Wasm.cancel!(resume)
							return Err(detail)
						}
					}
					$index = $index + 1
					$step = Wasm.resume!(resume, reply)?
				}
			}
		}
	}
}

load_journal! = |path| {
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
	Ok(recorded)
}

journal_limit : U64
journal_limit = 8 * 1024 * 1024

pin! : Wasm.Agent, Str, Str, Str => Try(List(U8), Codemode.RunError)
pin! = |agent, artifact, journal, source| {
	match File.read_synced_bytes!(journal, journal_limit) {
		Err({ kind: NotFound, .. }) => {
			bundle = Wasm.compile!(agent, source).map_err(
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

resolve! = |raw, recorded, path, runtime| {
	request = ToolRequest.decode(raw)?
	reply = match recorded {
		Ok(saved) => saved
		Err(_) => {
			fresh = runtime.dispatch!(request)
			append_file!(path, encode_line(fresh))?
			fresh
		}
	}
	# A wake can be retried without repeating the journaled enqueue.
	Codemode.{ agent, .. } = runtime
	match (request, reply, agent) {
		(SendSummary(_), Ok(id), Worker(_, wake!)) => wake!(id)?
		(CreateSession(_), Ok(id), Router(_, wake!)) | (SendToSession(_, _), Ok(id), Router(_, wake!)) => wake!(id)?
		_ => {}
	}
	Ok(reply)
}

recover_history : List(U8) -> Try({ retained : U64, recorded : List(Codemode.Outcome) }, Str)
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

parse_history : Str -> Try(List(Codemode.Outcome), Str)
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

encode_line : Codemode.Outcome -> Str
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

bounded_rows : List(a) -> Str where [a.Json.Encodable([])]
bounded_rows = |matches| {
	var $rows = []
	var $size = 2.U64
	for candidate in matches {
		row = Json.to_str(candidate)
		$size = $size + row.to_utf8().len() + 1
		if $size > 16384 {
			break
		}
		$rows = $rows.append(row)
	}
	"[${Str.join_with($rows, ",")}]"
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
