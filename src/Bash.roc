import pf.File
import pf.Process

Bash := [].{
	Error : [WorkspaceFailed(File.Error), InvalidVolumePath, ProcessFailed(Str)]

	run! : Str, Str => Try(Process.Output, Error)
	run! = |workspace, command| {
		directory = File.directory_path!(workspace).map_err(|error| WorkspaceFailed(error))?
		if directory.contains(":") {
			return Err(InvalidVolumePath)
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
		Process.run!("smolvm", args).map_err(|error| ProcessFailed(error))
	}
}
