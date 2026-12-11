import pf.Env
import pf.File
import pf.Hash
import pf.Process
import pf.Sandbox
import pf.Wasm
import "../../codemode-platform/router/main.roc" as router_main : Str
import "../../codemode-platform/router/Tools.roc" as router_tools : Str
import "../../codemode-platform/router/Wire.roc" as router_wire : Str
import "../../codemode-platform/worker/main.roc" as worker_main : Str
import "../../codemode-platform/worker/Tools.roc" as worker_tools : Str
import "../../codemode-platform/worker/Wire.roc" as worker_wire : Str
import wire.ToolRequest
import Session
import Storage
import Uuid

Codemode := { agent : [Worker(Str, (Str => Try({}, Str))), Router(Str, (Str => Try({}, Str)))], storage : Storage }.{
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

	dispatch! : Codemode, ToolRequest.Request => Try(Str, ToolRequest.Failure)
	dispatch! = |runtime, request| {
		Codemode.{ storage, agent } = runtime
		workspace = session_paths(runtime).workspace
		source_message = match agent {
			Router(id, _) => Ok(id)
			Worker(_, _) => Err(StorageFailed("Missing router source message"))
		}
		match request {
			Read({ path }) => read!(workspace, path, 16384)
			Write({ path, content }) => {
				write!(workspace, path, content)?
				Ok("Wrote ${path}")
			}
			Edit({ path, oldText, newText }) => {
				contents = read!(workspace, path, 65536)?
				updated = replace_unique(contents, oldText, newText)?
				write!(workspace, path, updated)?
				Ok("Edited ${path}")
			}
			Bash(command) => {
				# Reserve room for the exit status and truncation marker in the Wasm reply.
				{ status, output, truncated } = Sandbox.bash!(workspace, command, 16384 - 64).map_err(
					|error| match error {
						InvalidCommand => InvalidCommand
						SandboxUnavailable(detail) => SandboxUnavailable(detail)
						ExecutionFailed(detail) => ExecutionFailed(detail)
					},
				)?
				suffix = if truncated {
					"\n[output truncated]"
				} else {
					""
				}
				Ok("exit status: ${status.to_str()}\n${output}${suffix}")
			}
			SessionsList => storage.search_sessions!("").map_ok(bounded_rows).map_err(storage_error)
			SessionsSearch(query) => storage.search_sessions!(query).map_ok(bounded_rows).map_err(storage_error)
			SessionsRead(id, offset, count) => if count == 0 or count > 20 {
				Err(InvalidTurnCount)
			} else {
				storage.read_turns!(id, offset, count).map_ok(bounded_rows).map_err(session_error)
			}
			SendSummary(summary) => match agent {
				Worker(id, _) => storage.queue_summary!(id, summary).map_err(
					|error| match error {
						EmptyInstruction => EmptySummary
						_ => storage_error(error)
					},
				)
				Router(_, _) => Err(StorageFailed("Only workers can send summaries"))
			}
			CreateSession(text) => {
				source = source_message?
				id = Uuid.v4!().map_err(|RandomFailure(detail)| IdGenerationFailed(detail))?
				_ = storage.create_worker!(source, id, text).map_err(
					|error| match error {
						EmptyInstruction => EmptyInstruction
						_ => storage_error(error)
					},
				)?
				Ok(id)
			}
			SendToSession(id, text) => {
				_ = storage.send_input!(source_message?, id, text).map_err(
					|error| match error {
						EmptyInstruction => EmptyMessage
						_ => session_error(error)
					},
				)?
				Ok(id)
			}
		}
	}

	# Replay a synced outcome; retry an effect if it has no synced outcome.
	run! : Codemode, Str, Str => Try(Outcome, Str)
	run! = |runtime, event_id, source| {
		Codemode.{ agent, .. } = runtime
		if !event_id.split_on("-").all(|part| (U64.from_str(part) ?? 0) > 0) {
			return Err("Invalid codemode event ID")
		}
		hash = Hash.sha256!(source.to_utf8())
		directory = "${session_paths(runtime).codemode}/${event_id}-${hash}"
		File.create_dir_all_synced!(directory).map_err(|e| "Create codemode directory: ${e.detail}")?
		journal = "${directory}/codemode.jsonl"
		artifact = "${directory}/codemode.wasm"
		bundle = match File.read_synced_bytes!(artifact, bundle_limit) {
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

session_paths : Codemode -> Session.Paths
session_paths = |Codemode.{ agent, storage }| match agent {
	Router(_, _) => Session.paths(storage, Storage.router_session.id)
	Worker(id, _) => Session.paths(storage, id)
}

storage_error : Storage.Error -> [StorageFailed(Str)]
storage_error = |error| StorageFailed(Storage.error_message(error))

session_error : Storage.Error -> [SessionNotFound, StorageFailed(Str)]
session_error = |error| match error {
	NotFound => SessionNotFound
	_ => storage_error(error)
}

# Rebuild hosted tags before combining them with the other tool failures.
read! : Str, Str, U64 => Try(Str, File.ReadBeneathError)
read! = |workspace, path, limit| File.read_beneath!(workspace, path, limit).map_err(
	|error| match error {
		NotFound => NotFound
		PermissionDenied => PermissionDenied
		InvalidPath => InvalidPath
		InvalidUtf8 => InvalidUtf8
		FileTooBig => FileTooBig
		ReadFailed(detail) => ReadFailed(detail)
	},
)

write! : Str, Str, Str => Try({}, File.ReplaceBeneathError)
write! = |workspace, path, text| File.replace_beneath!(workspace, path, text).map_err(
	|error| match error {
		ParentNotFound => ParentNotFound
		PermissionDenied => PermissionDenied
		InvalidPath => InvalidPath
		WriteFailed(detail) => WriteFailed(detail)
	},
)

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

bundle_limit : U64
bundle_limit = 1024 * 1024

pin! : Codemode.Agent, Str, Str, Str => Try(List(U8), Codemode.RunError)
pin! = |agent, artifact, journal, source| {
	match File.read_synced_bytes!(journal, journal_limit) {
		Err({ kind: NotFound, .. }) => {
			bundle = Codemode.compile!(agent, source).map_err(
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

io_error : File.Failure(kind) -> Codemode.CompileError
io_error = |e| CompilerUnavailable(e.detail)

app_source : Str -> Str
app_source = |body| {
	indented = body.replace_each("\n", "\n    ")
	"app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n    ${indented}\n}\n"
}

build! : Codemode.Agent, Str, Str, U64 => Try(List(U8), Codemode.CompileError)
build! = |agent, source, dir, deadline| {
	(main, tools, wire) = match agent {
		Router => (router_main, router_tools, router_wire)
		Worker => (worker_main, worker_tools, worker_wire)
	}
	roc = File.real_path!(".tools/roc/roc").map_err(io_error)?
	bridge = File.real_path!("build/codemode/wasm-host.o").map_err(io_error)?
	File.create_dir_all!("${dir}/platform").map_err(io_error)?
	File.write!("${dir}/platform/main.roc", main.to_utf8()).map_err(io_error)?
	File.write!("${dir}/platform/Tools.roc", tools.to_utf8()).map_err(io_error)?
	File.write!("${dir}/platform/Wire.roc", wire.to_utf8()).map_err(io_error)?
	File.write!("${dir}/codemode.roc", app_source(source).to_utf8()).map_err(io_error)?
	build = command!(dir, deadline, [roc, "build", "--jobs=1", "--no-cache", "--opt=dev", "--target=wasm32", "--output=script.a", "codemode.roc"])?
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
		Err({ kind: FileTooBig, .. }) => return Err(CompilationFailure("Compiled bundle too large"))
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
	File.append_synced!(path, line, journal_limit).map_err(|error| "Append journal: ${error.detail}")
}

resolve! = |raw, recorded, path, runtime| {
	{ request, format } = ToolRequest.decode(raw)?
	reply = match recorded {
		Ok(saved) => saved
		Err(_) => {
			fresh = runtime.dispatch!(request).map_err(|error| ToolRequest.encode_error(format, error))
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
		return Err(EmptyMatch)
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
				Err(MultipleMatches)
			} else {
				Ok(before.concat(new).concat(after))
			}
		}
		[_] => Err(MatchNotFound)
		_ => Err(MultipleMatches)
	}
}

expect replace_unique("before\n雪\nafter", "雪", "rain") == Ok("before\nrain\nafter")
expect replace_unique("雪雪雪", "雪雪", "x") == Err(MultipleMatches)
