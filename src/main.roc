app [main!] { pf: platform "../platform/main.roc" }

import Bash
import pf.Env
import pf.File
import pf.Stderr
import pf.Stdout
import Echo
import Edit
import OpenAI
import Session

parse_message_args : List(Str) -> Try({ message : Str, session : [New, Existing(Str)] }, [InvalidMessageArgs])
parse_message_args = |args| match args {
	["--session", id, message] => Ok({ message, session: Existing(id) })
	[message, "--session", id] => Ok({ message, session: Existing(id) })
	["--session"] => Err(InvalidMessageArgs)
	[message] => Ok({ message, session: New })
	_ => Err(InvalidMessageArgs)
}

expect parse_message_args(["--session", "id", "hello"]) == Ok({ message: "hello", session: Existing("id") })
expect parse_message_args(["hello", "--session", "id"]) == Ok({ message: "hello", session: Existing("id") })
expect parse_message_args(["hello", "--session"]) == Err(InvalidMessageArgs)

handle_message! : List(Str) => Try({}, Str)
handle_message! = |args| {
	parsed = parse_message_args(args).map_err(|InvalidMessageArgs| "Invalid message")?
	key = Env.var!("OPENAI_API_KEY").map_err(
		|error| match error {
			NotFound => "OPENAI_API_KEY not found"
			InvalidUnicode => "OPENAI_API_KEY contains invalid unicode"
		},
	)?
	if key.is_empty() {
		return Err("OPENAI_API_KEY is empty")
	}
	conversation = match parsed.session {
		New => Session.create!(parsed.message).map_err(create_session_message)
		Existing(id) => Session.continue!(id, parsed.message).map_err(|error| continue_session_message(id, error))
	}?
	{ id, workspace, messages } = conversation
	run_turn!(key, id, workspace, messages.map(OpenAI.message_item))?
	Stdout.line!("session_id: ${id}")
	Ok({})
}

run_turn! : Str, Str, Str, List(OpenAI.InputItem) => Try({}, Str)
run_turn! = |key, id, workspace, input| {
	replies = OpenAI.send!(key, "gpt-6.2-sol", input).map_err(|error| "${open_ai_message(error)}\nsession_id: ${id}")?
	var $outputs = []
	for reply in replies {
		match reply {
			Text(text) => Session.append_reply!(id, text).map_err(|error| reply_error_message(id, error))?
			ToolCall(call) => {
				Session.append_tool_record!(id, Call(call)).map_err(|error| tool_record_error_message(id, error))?
				result = execute_tool_call!(workspace, call).map_err(|error| "${tool_error_message(error)}\nsession_id: ${id}")?
				Session.append_tool_record!(id, Result(result)).map_err(|error| tool_record_error_message(id, error))?
				$outputs = $outputs.append(OpenAI.tool_output(result.call_id, result.output))
			}
			Reasoning(_) => {}
		}
		Stdout.line!(Json.to_str(OpenAI.replay_item(reply)))
	}
	if $outputs.is_empty() {
		Ok({})
	} else {
		run_turn!(key, id, workspace, input.concat(replies.map(OpenAI.replay_item)).concat($outputs))
	}
}

execute_tool_call! : Str, OpenAI.ToolCall => Try(Session.ToolResult, [UnknownTool(Str), InvalidArguments(Str)])
execute_tool_call! = |workspace, call| {
	if call.name == "read" {
		parsed : Try({ path : Str }, _)
		parsed = Json.parse(call.arguments)
		args = parsed.map_err(|_| InvalidArguments(call.call_id))?
		output = match File.read_beneath!(workspace, args.path) {
			Ok(text) => text
			Err(error) => "Read failed: ${error.detail}"
		}
		return Ok({ call_id: call.call_id, name: call.name, output })
	}
	if call.name == "write" {
		parsed : Try({ path : Str, content : Str }, _)
		parsed = Json.parse(call.arguments)
		args = parsed.map_err(|_| InvalidArguments(call.call_id))?
		output = match File.write_beneath!(workspace, args.path, args.content) {
			Ok({}) => "Wrote ${args.path}"
			Err(error) => "Write failed: ${error.detail}"
		}
		return Ok({ call_id: call.call_id, name: call.name, output })
	}
	if call.name == "edit" {
		parsed : Try(Edit.Args, _)
		parsed = Json.parse(call.arguments)
		args = parsed.map_err(|_| InvalidArguments(call.call_id))?
		output = match Edit.run!(workspace, args) {
			Ok({}) => "Edited ${args.path}"
			Err(EmptyOldText) => "Edit failed: oldText must not be empty"
			Err(NoMatch) => "Edit failed: oldText not found"
			Err(MultipleMatches) => "Edit failed: oldText matches more than once"
			Err(ReadFailed(error)) => "Edit failed to read: ${error.detail}"
			Err(WriteFailed(error)) => "Edit failed to write: ${error.detail}"
		}
		return Ok({ call_id: call.call_id, name: call.name, output })
	}
	if call.name == "bash" {
		parsed : Try({ command : Str }, _)
		parsed = Json.parse(call.arguments)
		args = parsed.map_err(|_| InvalidArguments(call.call_id))?
		output = match Bash.run!(workspace, args.command) {
			Ok(result) => format_bash_output(result.status, result.output, result.truncated)
			Err(WorkspaceFailed(error)) => "Bash failed: ${error.detail}"
			Err(InvalidVolumePath) => "Bash failed: smolvm volume paths cannot contain ':'"
			Err(ProcessFailed(detail)) => "Bash failed to run smolvm: ${detail}"
		}
		return Ok({ call_id: call.call_id, name: call.name, output })
	}
	execute_tool_call(call)
}

format_bash_output : I32, Str, Bool -> Str
format_bash_output = |status, output, truncated| {
	suffix = if truncated {
		"\n[output truncated]"
	} else {
		""
	}
	"exit status: ${Str.inspect(status)}\n${output}${suffix}"
}

execute_tool_call : OpenAI.ToolCall -> Try(Session.ToolResult, [UnknownTool(Str), InvalidArguments(Str)])
execute_tool_call = |call| {
	if call.name != Echo.name {
		return Err(UnknownTool(call.name))
	}
	parsed : Try(Echo.Args, _)
	parsed = Json.parse(call.arguments)
	args = parsed.map_err(|_| InvalidArguments(call.call_id))?
	Ok({ call_id: call.call_id, name: call.name, output: Echo.run(args) })
}

reply_error_message = |id, error| {
	detail = match error {
		InvalidSessionId => "Invalid session ID"
		StateDirectoryFailed(reason) => state_directory_message(reason)
		AppendReplyFailed(io) => io.detail
	}
	"Could not save reply for session ${id}: ${detail}"
}

tool_record_error_message = |id, error| {
	detail = match error {
		InvalidSessionId => "Invalid session ID"
		StateDirectoryFailed(reason) => state_directory_message(reason)
		AppendToolRecordFailed(io) => io.detail
	}
	"Could not save tool record for session ${id}: ${detail}"
}

tool_error_message = |error| match error {
	UnknownTool(name) => "Unknown tool: ${name}"
	InvalidArguments(call_id) => "Invalid arguments for tool call ${call_id}"
}

expect execute_tool_call({ call_id: "call_1", name: "echo", arguments: "{\"text\":\"hello\"}" }) == Ok({ call_id: "call_1", name: "echo", output: "hello" })
expect execute_tool_call({ call_id: "call_1", name: "other", arguments: "{\"text\":\"hello\"}" }) == Err(UnknownTool("other"))
expect execute_tool_call({ call_id: "call_1", name: "echo", arguments: "{}" }) == Err(InvalidArguments("call_1"))

create_session_message = |error| match error {
	RandomFailure(reason) => "Could not generate session ID: ${reason}"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	CreateWorkspaceFailed(io) => "Could not create session workspace: ${io.detail}"
	CreateSessionFailed(io) => "Could not create session file: ${io.detail}"
}

continue_session_message = |id, error| match error {
	InvalidSessionId => "Invalid session ID"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	ReadSessionFailed(io) => if io.kind == NotFound {
		"Session not found: ${id}"
	} else {
		"Could not read session ${id}: ${io.detail}"
	}
	BadLine(line) => "Invalid history for session ${id} at line ${Str.inspect(line)}"
	CreateWorkspaceFailed(io) => "Could not create workspace for session ${id}: ${io.detail}"
	AppendMessageFailed(io) => "Could not save message for session ${id}: ${io.detail}"
}

open_ai_message : OpenAI.Error -> Str
open_ai_message = |error| match error {
	TransportError(detail) => "OpenAI request failed: ${detail}"
	HttpError(status, detail) => "OpenAI HTTP ${Str.inspect(status)}: ${detail}"
	InvalidUnicode => "OpenAI returned invalid UTF-8"
	InvalidResponse => "OpenAI returned an invalid response"
	ResponseNotCompleted(details) => {
		summary = "OpenAI response was not completed: ${details.status}"
		if details.reason.is_empty() {
			summary
		} else {
			"${summary} (${details.reason})"
		}
	}
	MissingContent => "OpenAI message has no content"
	MissingText => "OpenAI text output has no text"
	Refused => "OpenAI refused the request"
	InvalidToolCall => "OpenAI returned an invalid tool call"
}

state_directory_message : Session.DirectoryError -> Str
state_directory_message = |error| match error {
	NoStateDirectory => "No state directory: set XDG_STATE_HOME or HOME"
	InvalidHomePath => "HOME is not an absolute path"
}

handle_help! = || {
	Stdout.line!("Usage: birdcage message [--session <id>] <text>\n       birdcage message <text> --session <id>")
	0
}

main! = |args| {
	match args {
		["message", .. as rest] => match handle_message!(rest) {
			Ok({}) => 0
			Err(detail) => {
				Stderr.line!(detail)
				1
			}
		}
		["help"] => handle_help!()
		_ => {
			Stderr.line!("Invalid usage, run `birdcage help` for help")
			1
		}
	}
}
