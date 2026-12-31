import pf.Env
import pf.File
import pf.Process
import pf.Sandbox
import pf.Wasm
import "../../platform/repl/router/main.roc" as router_main : Str
import "../../platform/repl/router/Tools.roc" as router_tools : Str
import "../../platform/repl/worker/main.roc" as worker_main : Str
import "../../platform/repl/worker/Tools.roc" as worker_tools : Str
import wire.ToolRequest
import AgentSession
import Storage
import Uuid

Repl := { agent : [Worker, Router], workspace : Str, storage : Storage, send : (AgentSession.Send => Try(Str, Str)) }.{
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
		Repl.{ storage, agent, workspace, send: send! } = runtime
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
				Worker => Err("Only the router can read worker dialogue")
			}
			SendSummary(summary) => match agent {
				Worker => send!(Summary(summary))
				Router => Err("Only workers can send summaries")
			}
			CreateSession(text) => match agent {
				Router => send!(Create({ to: Uuid.v4!().map_err(|RandomFailure(detail)| detail)?, content: text }))
				Worker => Err("Missing router source message")
			}
			SendToSession(id, text) => match agent {
				Router => send!(To({ to: id, content: text }))
				Worker => Err("Missing router source message")
			}
		}
	}

	# Replay a committed reply; retry an effect if it has no committed reply.
	run! : Repl, I64, Str => Try(Outcome, Str)
	run! = |runtime, event_id, source| {
		match validate_source(source) {
			Err(detail) => return Ok(Err(detail))
			Ok(_) => {}
		}
		{ bundle, replies } = match recover!(runtime, event_id, source) {
			Ok(recovery) => recovery
			Err(CompilationFailure(detail)) => return Ok(Err(detail))
			Err(RunFailure(detail)) => return Err(detail)
		}
		var $index = 0.U64
		var $journal_bytes = 0.U64
		Repl.{ agent, .. } = runtime
		var $step = Wasm.eval!(bundle, { namespace: "birdcage_v1", name: "call_tool" }, interpreter_role(agent)).map_err(Str.inspect)?
		while True {
			match $step {
				Done(outcome) => {
					if $index < replies.len() {
						return Err("Guest finished before consuming the journal")
					}
					return Ok(outcome)
				}
				Next({ request, resume }) => {
					(reply, total) = match resolve!(runtime, event_id, $index, request, replies, $journal_bytes) {
						Ok(value) => value
						Err(detail) => {
							_ = Wasm.cancel!(resume)
							return Err(detail)
						}
					}
					$index = $index + 1
					$journal_bytes = total
					$step = Wasm.resume!(resume, reply).map_err(Str.inspect)?
				}
			}
		}
	}
}

# Saved programs can branch on the original tool error strings.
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

Recovery : { bundle : List(U8), replies : List(Repl.Outcome) }

recover! : Repl, I64, Str => Try(Recovery, Repl.RunError)
recover! = |runtime, event_id, source| {
	Repl.{ agent, storage, .. } = runtime
	match storage.repl_program!(event_id).map_err(recovery_error)? {
		Some({ bundle }) => {
			replies = storage.repl_replies!(event_id).map_err(recovery_error)?
			return Ok({ bundle, replies })
		}
		None => {}
	}
	bundle = if (Env.var!("BIRDCAGE_REPL") ?? "") == "interpreter" {
		Wasm.prepare_interpreter!(interpreter_role(agent), source).map_err(|detail| RunFailure(detail))?
	} else {
		Repl.compile!(agent, source).map_err(
			|error| match error {
				CompilationFailure(detail) => CompilationFailure(detail)
				CompilerUnavailable(detail) => RunFailure(detail)
			},
		)?
	}
	storage.save_repl_program!(event_id, source, bundle).map_err(recovery_error)?
	Ok({ bundle, replies: [] })
}

interpreter_role : Repl.Agent -> U8
interpreter_role = |agent| match agent {
	Worker => 0
	Router => 1
}

recovery_error = |error| RunFailure(Storage.error_message(error))

resolve! = |runtime, event_id, index, raw, replies, journal_bytes| {
	(reply, fresh) = match replies.get(index) {
		Ok(value) => (value, False)
		Err(_) => {
			# Don't dispatch if even an empty reply won't fit.
			_ = charge_reply(journal_bytes, Ok(""))?
			(runtime.dispatch!(ToolRequest.decode(raw)?), True)
		}
	}
	total = charge_reply(journal_bytes, reply)?
	if fresh {
		Repl.{ storage, .. } = runtime
		storage.append_repl_reply!(event_id, index.to_i64_wrap(), reply, total.to_i64_wrap()).map_err(Storage.error_message)?
	}
	Ok((reply, total))
}

charge_reply : U64, Repl.Outcome -> Try(U64, Str)
charge_reply = |journal_bytes, reply| {
	text = match reply {
		Ok(value) | Err(value) => value
	}
	# Charge per row too, so a stream of empty replies cannot grow without bound.
	total = journal_bytes + text.to_utf8().len() + 32
	if total > 8 * 1024 * 1024 {
		Err("REPL journal budget exceeded")
	} else {
		Ok(total)
	}
}

expect {
	bytes = charge_reply(8388608 - 71, Ok("雪")) ?? 0
	bytes == 8388608 - 36 and charge_reply(bytes, Err("🦜")) == Ok(8388608)
}

expect charge_reply(8388608 - 32, Ok("")) == Ok(8388608)
expect charge_reply(8388608 - 31, Ok("")).is_err()

io_error = |error| CompilerUnavailable(Str.inspect(error))

app_source : Str -> Str
app_source = |body| {
	indented = body.replace_each("\n", "\n    ")
	"app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n    ${indented}\n}\n"
}

max_compilation_file_bytes = 32 * 1024 * 1024

build! : Repl.Agent, Str, Str, U64 => Try(List(U8), Repl.CompileError)
build! = |agent, source, dir, deadline| {
	(main, tools) = match agent {
		Router => (router_main, router_tools)
		Worker => (worker_main, worker_tools)
	}
	roc = File.real_path!(".tools/roc/roc").map_err(io_error)?
	bridge = File.read_bytes!("build/repl/wasm-host.o", max_compilation_file_bytes).map_err(io_error)?
	target_dir = "${dir}/platform/targets/wasm32"
	File.create_dir_all!(target_dir).map_err(io_error)?
	File.write!("${target_dir}/host.wasm", bridge).map_err(io_error)?
	File.write!("${dir}/platform/main.roc", main.to_utf8()).map_err(io_error)?
	File.write!("${dir}/platform/Tools.roc", tools.to_utf8()).map_err(io_error)?
	File.write!("${dir}/repl.roc", app_source(source).to_utf8()).map_err(io_error)?
	compile_guest!(roc, dir, deadline)?
	bytes = match File.read_bytes!("${dir}/guest.wasm", 1024 * 1024) {
		Ok(bundle) => bundle
		Err(FileTooBig) => return Err(CompilationFailure("Compiled bundle too large"))
		Err(e) => return Err(io_error(e))
	}
	if bytes.take_first(8) != [0, 97, 115, 109, 1, 0, 0, 0] {
		return Err(CompilerUnavailable("Invalid Wasm output"))
	}
	Ok(bytes)
}

compile_guest! = |roc, dir, deadline| {
	now = Process.monotonic_ms!()
	if now >= deadline {
		return Err(CompilerUnavailable("Compilation timed out"))
	}
	path = Env.var!("PATH").map_err(|_| CompilerUnavailable("Missing PATH"))?
	{ status, output } = Process.run!(
		[roc, "build", "--no-color", "--jobs=1", "--no-cache", "--opt=dev", "--target=wasm32", "--output=guest.wasm", "repl.roc"],
		{
			directory: dir,
			env: [{ name: "HOME", value: dir }, { name: "TMPDIR", value: dir }, { name: "PATH", value: path }],
			timeout_ms: deadline - now,
			cpu_seconds: 25,
			memory_bytes: 1024 * 1024 * 1024,
			file_bytes: max_compilation_file_bytes,
			output_bytes: 4096,
		},
	).map_err(|e| CompilerUnavailable(Str.inspect(e)))?
	compiler_result(status, Str.from_utf8_lossy(output))
}

compiler_result = |status, detail| match status {
	0 => Ok({})
	1 | 2 => {
		# The pinned CLI uses exit 1 for both source errors and link failures.
		if detail.trim().ends_with("\n\nThe linker failed while building for target wasm32.\n\nError: LinkFailed") {
			Err(CompilerUnavailable(detail))
		} else {
			Err(
				CompilationFailure(
					if detail.is_empty() {
						"Roc compilation failed"
					} else {
						detail
					},
				),
			)
		}
	}
	124 => Err(CompilerUnavailable("Compilation timed out"))
	_ => Err(CompilerUnavailable("Roc build exited ${status.to_str()}"))
}

expect {
	detail = "wasm-ld: error: unknown file type: host.wasm\n── ✗ linker failed ──\n\nThe linker failed while building for target wasm32.\n\nError: LinkFailed\n\n"
	compiler_result(1, detail) == Err(CompilerUnavailable(detail))
}

expect {
	detail = "Nothing is named missing in this scope.\n\n    missing(\"Error: LinkFailed\")\n    ^^^^^^^\n\n1 error and 0 warnings found.\n"
	compiler_result(1, detail) == Err(CompilationFailure(detail))
}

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
