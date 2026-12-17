import pf.Env
import pf.File
import pf.Hash
import pf.Process
import pf.Sandbox
import pf.Wasm
import "../../platform/repl/router/main.roc" as router_main : Str
import "../../platform/repl/router/Tools.roc" as router_tools : Str
import "../../platform/repl/worker/main.roc" as worker_main : Str
import "../../platform/repl/worker/Tools.roc" as worker_tools : Str
import wire.ToolRequest
import AgentSession
import Session
import Storage
import Uuid

Repl := { agent : [Worker(Str), Router], storage : Storage, send : (AgentSession.Send => Try(Str, Str)) }.{
	Outcome : Try(Str, Str)
	RunError : [CompilationFailure(Str), RunFailure(Str)]
	Agent : [Router, Worker]
	CompileError : [CompilationFailure(Str), CompilerUnavailable(Str)]

	validate_source : Str -> Try(Str, Str)
	validate_source = |source| if source.to_utf8().len() > 16 * 1024 or source.trim().is_empty() {
		Err("expected a nonempty main! body of at most 16 KiB")
	} else {
		Ok(source)
	}

	compile! : Agent, Str => Try(List(U8), CompileError)
	compile! = |agent, source| {
		_ = validate_source(source).map_err(|detail| CompilationFailure(detail))?
		deadline = Process.monotonic_ms!() + 35000
		dir = File.temp_dir!("/tmp/birdcage-compile-").map_err(io_error)?
		result = build!(agent, source, dir, deadline)
		File.remove_tree!(dir).map_err(io_error)?
		result
	}

	dispatch! : Repl, ToolRequest.Request => Try(Str, Str)
	dispatch! = |runtime, request| {
		Repl.{ storage, agent, send: send! } = runtime
		workspace = session_paths(runtime).workspace
		match request {
			Read({ path }) => File.read_beneath!(workspace, path, 16384).map_err(read_error)
			Write({ path, content }) => {
				File.replace_beneath!(workspace, path, content).map_err(write_error)?
				Ok("Wrote ${path}")
			}
			Edit({ path, oldText, newText }) => {
				contents = File.read_beneath!(workspace, path, 65536).map_err(read_error)?
				updated = replace_unique(contents, oldText, newText)?
				File.replace_beneath!(workspace, path, updated).map_err(write_error)?
				Ok("Edited ${path}")
			}
			Bash(command) => {
				# Reserve room for the exit status and truncation marker in the Wasm reply.
				{ status, output, truncated } = Sandbox.bash!(workspace, command, 16384 - 64).map_err(
					|error| match error {
						InvalidCommand => "EmbeddedNul"
						SandboxUnavailable(detail) | ExecutionFailed(detail) => detail
					},
				)?
				suffix = if truncated {
					"\n[output truncated]"
				} else {
					""
				}
				Ok("exit status: ${status.to_str()}\n${output}${suffix}")
			}
			SessionsList => storage.search_sessions!("").map_ok(candidate_rows).map_err(Storage.error_message)
			SessionsSearch(query) => storage.search_sessions!(query).map_ok(candidate_rows).map_err(Storage.error_message)
			SessionsRead(id, cursor) => match agent {
				Router => {
					start = dialogue_cursor(cursor)?
					rows = storage.read_dialogue!(id, start.id, dialogue_page_size.to_i64() + 1).map_err(Storage.error_message)?
					dialogue_page(rows, start)
				}
				Worker(_) => Err("Only the router can read worker dialogue")
			}
			SendSummary(summary) => match agent {
				Worker(_) => send!(Summary(summary))
				Router => Err("Only workers can send summaries")
			}
			CreateSession(text) => match agent {
				Router => send!(Create({ to: Uuid.v4!().map_err(|RandomFailure(detail)| detail)?, content: text }))
				Worker(_) => Err("Missing router source message")
			}
			SendToSession(id, text) => match agent {
				Router => send!(To({ to: id, content: text }))
				Worker(_) => Err("Missing router source message")
			}
		}
	}

	# Replay a synced outcome; retry an effect if it has no synced outcome.
	run! : Repl, I64, Str => Try(Outcome, Str)
	run! = |runtime, event_id, source| {
		match validate_source(source) {
			Err(detail) => return Ok(Err(detail))
			Ok(_) => {}
		}
		Repl.{ agent, .. } = runtime
		hash = Hash.sha256!(source.to_utf8())
		directory = "${session_paths(runtime).repl}/${event_id.to_str()}-${hash}"
		File.create_dir_all_synced!(directory).map_err(|e| "Create REPL directory: ${Str.inspect(e)}")?
		journal = "${directory}/repl.jsonl"
		artifact = "${directory}/repl.wasm"
		bundle = match File.read_synced_bytes!(artifact, bundle_limit) {
			Ok(saved) => saved
			Err(NotFound) => match pin!(
				match agent {
					Router => Router
					Worker(_) => Worker
				},
				artifact,
				journal,
				source,
			) {
				Ok(bytes) => bytes
				Err(CompilationFailure(detail)) => return Ok(Err(detail))
				Err(RunFailure(detail)) => return Err(detail)
			}
			Err(error) => return Err("Read Wasm bundle: ${Str.inspect(error)}")
		}
		recorded = load_journal!(journal)?
		var $index = 0.U64
		var $step = Wasm.eval!(bundle, { namespace: "birdcage_v1", name: "call_tool" }).map_err(Str.inspect)?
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
					$step = Wasm.resume!(resume, reply).map_err(Str.inspect)?
				}
			}
		}
	}
}

session_paths : Repl -> Session.Paths
session_paths = |Repl.{ agent, storage, .. }| match agent {
	Router => Session.paths(storage, Storage.router_session_id)
	Worker(id) => Session.paths(storage, id)
}

# Pinned programs can branch on the original tool error strings.
read_error : File.ReadBeneathError -> Str
read_error = |error| match error {
	NotFound => "No such file or directory"
	PermissionDenied => "Permission denied"
	InvalidPath => "InvalidPath"
	InvalidUtf8 => "InvalidUtf8"
	FileTooBig => "StreamTooLong"
	ReadFailed(detail) => detail
}

write_error : File.ReplaceBeneathError -> Str
write_error = |error| match error {
	ParentNotFound => "No such file or directory"
	PermissionDenied => "Permission denied"
	InvalidPath => "InvalidPath"
	WriteFailed(detail) => detail
}

load_journal! = |path| {
	bytes = match File.read_synced_bytes!(path, journal_limit) {
		Ok(saved) => saved
		Err(NotFound) => {
			_ = append_file!(path, "")?
			[]
		}
		Err(error) => return Err("Read journal: ${Str.inspect(error)}")
	}
	{ retained, recorded } = recover_history(bytes)?
	if retained < bytes.len() {
		_ = File.shrink_synced!(path, retained).map_err(|error| "Trim journal tail: ${Str.inspect(error)}")?
	}
	Ok(recorded)
}

journal_limit : U64
journal_limit = 8 * 1024 * 1024

bundle_limit : U64
bundle_limit = 1024 * 1024

pin! : Repl.Agent, Str, Str, Str => Try(List(U8), Repl.RunError)
pin! = |agent, artifact, journal, source| {
	match File.read_synced_bytes!(journal, journal_limit) {
		Err(NotFound) => {
			bundle = Repl.compile!(agent, source).map_err(
				|error| match error {
					CompilationFailure(detail) => CompilationFailure(detail)
					CompilerUnavailable(detail) => RunFailure(detail)
				},
			)?
			_ = File.create_synced!(artifact, bundle).map_err(|error| RunFailure("Pin Wasm bundle: ${Str.inspect(error)}"))?
			Ok(bundle)
		}
		Ok(_) => Err(RunFailure("Journal exists without its Wasm bundle"))
		Err(error) => Err(RunFailure("Read journal: ${Str.inspect(error)}"))
	}
}

io_error = |error| CompilerUnavailable(Str.inspect(error))

app_source : Str -> Str
app_source = |body| {
	indented = body.replace_each("\n", "\n    ")
	"app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n    ${indented}\n}\n"
}

build! : Repl.Agent, Str, Str, U64 => Try(List(U8), Repl.CompileError)
build! = |agent, source, dir, deadline| {
	(main, tools) = match agent {
		Router => (router_main, router_tools)
		Worker => (worker_main, worker_tools)
	}
	roc = File.real_path!(".tools/roc/roc").map_err(io_error)?
	bridge = File.real_path!("build/repl/wasm-host.o").map_err(io_error)?
	File.create_dir_all!("${dir}/platform").map_err(io_error)?
	File.write!("${dir}/platform/main.roc", main.to_utf8()).map_err(io_error)?
	File.write!("${dir}/platform/Tools.roc", tools.to_utf8()).map_err(io_error)?
	File.write!("${dir}/repl.roc", app_source(source).to_utf8()).map_err(io_error)?
	build = command!(dir, deadline, [roc, "build", "--jobs=1", "--no-cache", "--opt=dev", "--target=wasm32", "--output=script.a", "repl.roc"])?
	match build.status {
		0 => {}
		1 | 2 => {
			detail = if build.output.is_empty() {
				"Roc compilation failed"
			} else {
				Str.from_utf8_lossy(build.output)
			}
			return Err(CompilationFailure(detail))
		}
		status => return Err(CompilerUnavailable("Roc build exited ${status.to_str()}"))
	}
	link = command!(dir, deadline, ["zig", "wasm-ld", "--threads=1", "--no-entry", "--export=run", "--export-memory", "--max-memory=4194304", bridge, "script.a", "-o", "guest.wasm"])?
	if link.status != 0 {
		return Err(CompilerUnavailable("Wasm linker exited ${link.status.to_str()}"))
	}
	bytes = match File.read_bytes!("${dir}/guest.wasm", bundle_limit) {
		Ok(bundle) => bundle
		Err(FileTooBig) => return Err(CompilationFailure("Compiled bundle too large"))
		Err(e) => return Err(io_error(e))
	}
	if bytes.take_first(8) != [0, 97, 115, 109, 1, 0, 0, 0] {
		return Err(CompilerUnavailable("Invalid Wasm output"))
	}
	Ok(bytes)
}

command! = |dir, deadline, argv| {
	now = Process.monotonic_ms!()
	if now >= deadline {
		return Err(CompilerUnavailable("Compilation timed out"))
	}
	path = Env.var!("PATH").map_err(|_| CompilerUnavailable("Missing PATH"))?
	result = Process.run!(
		argv,
		{
			directory: dir,
			env: [{ name: "HOME", value: dir }, { name: "TMPDIR", value: dir }, { name: "PATH", value: path }],
			timeout_ms: deadline - now,
			cpu_seconds: 25,
			memory_bytes: 1024 * 1024 * 1024,
			file_bytes: 32 * 1024 * 1024,
			output_bytes: 4096,
		},
	).map_err(|e| CompilerUnavailable(Str.inspect(e)))?
	if result.status == 124 {
		return Err(CompilerUnavailable("Compilation timed out"))
	}
	Ok(result)
}

append_file! = |path, line| {
	File.append_synced!(path, line, journal_limit).map_err(|error| "Append journal: ${Str.inspect(error)}")
}

resolve! = |raw, recorded, path, runtime| match recorded {
	Ok(saved) => Ok(saved)
	Err(_) => {
		request = ToolRequest.decode(raw)?
		reply = runtime.dispatch!(request)
		append_file!(path, encode_line(reply))?
		Ok(reply)
	}
}

recover_history : List(U8) -> Try({ retained : U64, recorded : List(Repl.Outcome) }, Str)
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

parse_history : Str -> Try(List(Repl.Outcome), Str)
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

encode_line : Repl.Outcome -> Str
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

candidate_rows : List(Storage.Candidate) -> Str
candidate_rows = |rows| {
	text = |value| match value {
		None => ""
		Some(content) => content
	}
	bounded_rows(
		rows.map(
			|row| {
				id: row.id,
				title: row.title,
				summary: row.summary,
				opening: text(row.opening),
				latest_outcome: text(row.latest_outcome),
				active_instruction: text(row.active_instruction),
			},
		),
	)
}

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

DialogueCursor : { id : I64, offset : U64 }

invalid_dialogue_cursor = "Invalid dialogue cursor"

dialogue_cursor : Str -> Try(DialogueCursor, Str)
dialogue_cursor = |cursor| match cursor.split_on(":") {
	[""] => Ok({ id: -9223372036854775808.I64, offset: 0 })
	[id, offset] => Ok({
		id: I64.from_str(id).map_err(|_| invalid_dialogue_cursor)?,
		offset: U64.from_str(offset).map_err(|_| invalid_dialogue_cursor)?,
	})
	_ => Err(invalid_dialogue_cursor)
}

dialogue_page_size : U8
dialogue_page_size = 32

dialogue_reply = |entries, next_cursor| "{\"entries\":[${Str.join_with(entries, ",")}],\"next_cursor\":${Json.to_str(next_cursor)}}"

dialogue_page : List(Storage.Dialogue), DialogueCursor -> Try(Str, Str)
dialogue_page = |rows, start| {
	if start.offset > 0 and rows.first().map_ok(|row| row.event_id) != Ok(start.id) {
		return Err(invalid_dialogue_cursor)
	}
	var $entries = []
	# Reserve room for the JSON envelope and the longest possible cursor (i64:u64).
	var $size = dialogue_reply([], "-9223372036854775808:18446744073709551615").to_utf8().len()
	for row in rows.take_first(dialogue_page_size.to_u64()) {
		id = row.event_id.to_str()
		offset = if row.event_id == start.id {
			start.offset
		} else {
			0
		}
		bytes = row.content.to_utf8()
		if offset > 0 and (offset >= bytes.len() or utf8_continuation(bytes, offset)) {
			return Err(invalid_dialogue_cursor)
		}
		# 2048 raw bytes fit even if JSON escapes each as six bytes. Don't split a code point.
		var $end = if bytes.len() - offset > 2048 {
			offset + 2048
		} else {
			bytes.len()
		}
		while utf8_continuation(bytes, $end) {
			$end = $end - 1
		}
		content = Str.from_utf8(bytes.take_first($end).drop_first(offset)).map_err(|_| "Invalid dialogue text")?
		entry = Json.to_str({
			event_id: id,
			turn_id: match row.turn_id {
				Some(turn) => turn.to_str()
				None => ""
			},
			kind: row.kind,
			phase: match row.phase {
				Some(phase) => phase
				None => ""
			},
			content,
		})
		$size = $size + entry.to_utf8().len() + 1
		if $size > 16384.U64 {
			return Ok(dialogue_reply($entries, "${id}:${offset.to_str()}"))
		}
		$entries = $entries.append(entry)
		if $end < bytes.len() {
			return Ok(dialogue_reply($entries, "${id}:${$end.to_str()}"))
		}
	}
	next = match rows.get(dialogue_page_size.to_u64()) {
		Ok(row) => "${row.event_id.to_str()}:0"
		Err(_) => ""
	}
	Ok(dialogue_reply($entries, next))
}

utf8_continuation = |bytes, index| match bytes.get(index) {
	Ok(byte) => byte >= 0x80 and byte < 0xc0
	Err(_) => False
}

DialogueEntry : { event_id : Str, turn_id : Str, kind : Str, phase : Str, content : Str }

expect {
	# More than 100 entries in one turn, plus a single heavily escaped, oversized entry.
	turn = 9007199254740993.I64
	control = Str.from_utf8([0, 1, 31]) ?? ""
	medium = Str.join_with(List.repeat("\"\\\n${control}", 300), "")
	large = Str.join_with(List.repeat("雪🦜\"\\\n${control}", 4000), "")
	entry = |id, content| { event_id: id, turn_id: Some(turn), kind: "assistant", phase: Some("commentary"), content }
	var $rows = []
	for _ in List.repeat({}, 105) {
		i = $rows.len()
		$rows = $rows.append(
			entry(
				turn + 1 + (i.to_i64_try() ?? 0),
				if i < 10 {
					medium
				} else {
					i.to_str()
				},
			),
		)
	}
	rows = $rows.append(entry(9223372036854775807.I64, large))
	verify_dialogue(rows) == Ok({})
}

verify_dialogue : List(Storage.Dialogue) -> Try({}, Str)
verify_dialogue = |rows| {
	var $cursor = ""
	var $seen = []
	for _ in List.repeat({}, 128) {
		start = dialogue_cursor($cursor)?
		batch = rows.keep_if(|row| row.event_id >= start.id).take_first(dialogue_page_size.to_u64() + 1)
		reply = dialogue_page(batch, start)?
		page : Try({ next_cursor : Str, entries : List(DialogueEntry) }, _)
		page = Json.parse(reply)
		{ next_cursor, entries } = page.map_err(|_| "Invalid reply JSON")?
		if reply.to_utf8().len() > 16384 or entries.is_empty() {
			return Err("Invalid page size")
		}
		for e in entries {
			$seen = match $seen.last() {
				Ok(last) if last.event_id == e.event_id => $seen.drop_last(1).append({ ..e, content: last.content.concat(e.content) })
				_ => $seen.append(e)
			}
		}
		$cursor = next_cursor
		if $cursor.is_empty() {
			expected = rows.map(
				|row| {
					event_id: row.event_id.to_str(),
					turn_id: "9007199254740993",
					kind: "assistant",
					phase: "commentary",
					content: row.content,
				},
			)
			return if $seen == expected {
				Ok({})
			} else {
				Err("Dialogue lost, duplicated, or out of order")
			}
		}
	}
	Err("Dialogue cursor did not terminate")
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
