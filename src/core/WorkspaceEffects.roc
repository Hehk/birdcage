import pf.File
import pf.Process
import Edit

Request : { write ?: { path : Str, content : Str }, edit ?: Edit.Args, bash ?: Str }

WorkspaceEffects := [].{
	Operation : [Read(Str), Call(Str)]

	run! : Str, Operation => Try(Str, Str)
	run! = |workspace, operation| {
		payload = match operation {
			Read(path) => return File.read_beneath!(workspace, path).map_err(|e| e.detail)
			Call(args) => args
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
	{ status, output, truncated } = Process.run!("birdcage-workspace-bash", [directory, command])?
	suffix = if truncated {
		"\n[output truncated]"
	} else {
		""
	}
	Ok("exit status: ${Str.inspect(status)}\n${output}${suffix}")
}
