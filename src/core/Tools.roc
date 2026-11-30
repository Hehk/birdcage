import pf.File
import pf.Process
import Edit

Tools := [].{
	Property : { type : Str }
	Properties : { path ?: Property, content ?: Property, command ?: Property, oldText ?: Property, newText ?: Property }
	Definition : { name : Str, description : Str, properties : Properties, required : List(Str) }
	Error : [UnknownTool(Str), InvalidArguments]
	BashError : [WorkspaceFailed(File.Error), InvalidVolumePath, ProcessFailed(Str)]
	Tool : { definition : Definition, handler : (Str, Str => Try(Str, Error)) }

	registry : List(Tool)
	registry = [read, write, bash, edit]

	definitions : List(Definition)
	definitions = registry.map(|tool| tool.definition)

	run! : Str, Str, Str => Try(Str, Error)
	run! = |workspace, name, arguments| {
		for tool in registry {
			if tool.definition.name == name {
				handler! = tool.handler
				return handler!(workspace, arguments)
			}
		}
		Err(UnknownTool(name))
	}
}

string_property : Tools.Property
string_property = { type: "string" }

read : Tools.Tool
read = {
	definition: {
		name: "read",
		description: "Read a UTF-8 file (up to 64 KiB) at a relative path inside the session workspace.",
		properties: { path: string_property },
		required: ["path"],
	},
	handler: |workspace, arguments| {
		parsed : Try({ path : Str }, _)
		parsed = Json.parse(arguments)
		args = parsed.map_err(|_| InvalidArguments)?
		Ok(
			match File.read_beneath!(workspace, args.path) {
				Ok(text) => text
				Err(error) => "Read failed: ${error.detail}"
			},
		)
	},
}

write : Tools.Tool
write = {
	definition: {
		name: "write",
		description: "Create or replace a UTF-8 file at a relative path inside the session workspace. The parent directory must exist.",
		properties: { path: string_property, content: string_property },
		required: ["path", "content"],
	},
	handler: |workspace, arguments| {
		parsed : Try({ path : Str, content : Str }, _)
		parsed = Json.parse(arguments)
		args = parsed.map_err(|_| InvalidArguments)?
		Ok(
			match File.write_beneath!(workspace, args.path, args.content) {
				Ok({}) => "Wrote ${args.path}"
				Err(error) => "Write failed: ${error.detail}"
			},
		)
	},
}

bash : Tools.Tool
bash = {
	definition: {
		name: "bash",
		description: "Run a Bash command in the session workspace without network access. Returns exit status and up to 64 KiB of combined stdout and stderr. Times out after 30 seconds.",
		properties: { command: string_property },
		required: ["command"],
	},
	handler: |workspace, arguments| {
		parsed : Try({ command : Str }, _)
		parsed = Json.parse(arguments)
		args = parsed.map_err(|_| InvalidArguments)?
		res = match run_bash!(workspace, args.command) {
			Ok({ status, output, truncated }) => {
				suffix = if truncated {
					"\n[output truncated]"
				} else {
					""
				}
				"exit status: ${Str.inspect(status)}\n${output}${suffix}"
			}
			Err(WorkspaceFailed(error)) => "Bash failed: ${error.detail}"
			Err(InvalidVolumePath) => "Bash failed: smolvm volume paths cannot contain ':'"
			Err(ProcessFailed(detail)) => "Bash failed to run smolvm: ${detail}"
		}
		Ok(res)
	},
}

run_bash! : Str, Str => Try(Process.Output, Tools.BashError)
run_bash! = |workspace, command| {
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

edit : Tools.Tool
edit = {
	definition: {
		name: "edit",
		description: "Replace exactly one occurrence of oldText with newText in a UTF-8 workspace file up to 64 KiB. Use a relative path and include enough exact context to make the match unique.",
		properties: { path: string_property, oldText: string_property, newText: string_property },
		required: ["path", "oldText", "newText"],
	},
	handler: |workspace, arguments| {
		parsed : Try(Edit.Args, _)
		parsed = Json.parse(arguments)
		args = parsed.map_err(|_| InvalidArguments)?
		res = match Edit.run!(workspace, args) {
			Ok({}) => "Edited ${args.path}"
			Err(EmptyOldText) => "Edit failed: oldText must not be empty"
			Err(NoMatch) => "Edit failed: oldText not found"
			Err(MultipleMatches) => "Edit failed: oldText matches more than once"
			Err(ReadFailed(error)) => "Edit failed to read: ${error.detail}"
			Err(WriteFailed(error)) => "Edit failed to write: ${error.detail}"
		}
		Ok(res)
	},
}
