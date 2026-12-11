import Env
import File
import Process
import "../codemode-platform/router/main.roc" as router_main : Str
import "../codemode-platform/router/Tools.roc" as router_tools : Str
import "../codemode-platform/worker/main.roc" as worker_main : Str
import "../codemode-platform/worker/Tools.roc" as worker_tools : Str

Wasm := [].{
	Resume : U64
	Step : [Next({ request : Str, resume : Resume }), Done(Try(Str, Str))]

	Agent : [Router, Worker]

	source_hash! : Str => Str

	bundle_limit : U64
	bundle_limit = 1024 * 1024

	CompileError : [CompilationFailure(Str), CompilerUnavailable(Str)]

	## Compile a codemode main! body against the selected agent platform.
	compile! : Agent, Str => Try(List(U8), CompileError)
	compile! = |agent, source| {
		if source.to_utf8().len() > 16 * 1024 or source.trim().is_empty() {
			return Err(CompilationFailure("Expected a nonempty main! body of at most 16 KiB"))
		}
		deadline = Process.monotonic_ms!() + 35000
		dir = File.temp_dir!("/tmp/birdcage-compile-").map_err(io_error)?
		result = build!(agent, source, dir, deadline)
		File.remove_tree!(dir).map_err(io_error)?
		result
	}

	## Run to the first tool request or to completion.
	eval! : List(U8) => Try(Step, Str)

	## Consume the current handle and run to the next tool request or to completion.
	resume! : Resume, Try(Str, Str) => Try(Step, Str)

	## Release a suspended invocation instead of resuming it.
	cancel! : Resume => Try({}, Str)
}

io_error : File.Error -> Wasm.CompileError
io_error = |e| CompilerUnavailable(e.detail)

app_source : Str -> Str
app_source = |body| {
	indented = body.replace_each("\n", "\n    ")
	"app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n    ${indented}\n}\n"
}

build! : Wasm.Agent, Str, Str, U64 => Try(List(U8), Wasm.CompileError)
build! = |agent, source, dir, deadline| {
	(main, tools) = match agent {
		Router => (router_main, router_tools)
		Worker => (worker_main, worker_tools)
	}
	roc = File.real_path!(".tools/roc/roc").map_err(io_error)?
	bridge = File.real_path!("build/codemode/wasm-host.o").map_err(io_error)?
	File.create_dir_all!("${dir}/platform").map_err(io_error)?
	File.write!("${dir}/platform/main.roc", main.to_utf8()).map_err(io_error)?
	File.write!("${dir}/platform/Tools.roc", tools.to_utf8()).map_err(io_error)?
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
	bytes = match File.read_bytes!("${dir}/guest.wasm", Wasm.bundle_limit) {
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
	).map_err(|e| CompilerUnavailable(e))?
	if result.status == 124 {
		return Err(CompilerUnavailable("Compilation timed out"))
	}
	Ok(result)
}
