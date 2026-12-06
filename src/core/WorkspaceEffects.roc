import pf.File
import pf.Process
import Edit

Request : { write ?: { path : Str, content : Str }, edit ?: Edit.Args, bash ?: Str }

WorkspaceEffects := [].{
	run! : Str, Str, Str => Try(Str, Str)
	run! = |workspace, kind, payload| {
		if kind == "read" {
			return File.read_beneath!(workspace, payload).map_err(|e| e.detail)
		}
		request : Request
		request = Json.parse(payload).map_err(|_| "Invalid workspace request")?
		match (request.?write, request.?edit, request.?bash) {
			(Ok({ path, content }), Err(_), Err(_)) => {
				File.write_beneath!(workspace, path, content).map_err(|e| e.detail)?
				Ok("Wrote ${path}")
			}
			(Err(_), Ok(args), Err(_)) => {
				Edit.run!(workspace, args).map_err(
					|e| match e {
						EmptyOldText => "oldText must not be empty"
						NoMatch => "oldText not found"
						MultipleMatches => "oldText matches more than once"
						ReadFailed(error) => error.detail
						WriteFailed(error) => error.detail
					},
				)?
				Ok("Edited ${args.path}")
			}
			(Err(_), Err(_), Ok(command)) => bash!(workspace, command)
			_ => Err("Invalid workspace request")
		}
	}
}

bash! : Str, Str => Try(Str, Str)
bash! = |workspace, command| {
	directory = File.directory_path!(workspace).map_err(|e| e.detail)?
	if directory.contains(":") {
		return Err("smolvm volume paths cannot contain ':'")
	}
	args = [
		"machine",
		"run",
		"--image",
		"debian:bookworm-slim",
		"--unprivileged",
		"--timeout",
		"30s",
		"--volume",
		"${directory}:/workspace:rw",
		"--workdir",
		"/workspace",
		"--",
		"/bin/bash",
		"--noprofile",
		"--norc",
		"-c",
		command,
	]
	{ status, output, truncated } = Process.run!("smolvm", args)?
	suffix = if truncated {
		"\n[output truncated]"
	} else {
		""
	}
	Ok("exit status: ${Str.inspect(status)}\n${output}${suffix}")
}
