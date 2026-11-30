import OpenAI
import Session
import Tools

Core := [].{
	SessionTarget : [New, Existing(Str)]
	Reply : OpenAI.Reply
	OnReply : Reply => {}

	message! : Str, SessionTarget, Str, OnReply => Try(Str, Str)
	message! = |key, target, message, on_reply!| {
		conversation = match target {
			New => Session.create!(message).map_err(create_session_message)
			Existing(id) => Session.continue!(id, message).map_err(|error| continue_session_message(id, error))
		}?
		{ id, workspace, messages } = conversation
		run_turn!(key, id, workspace, messages.map(OpenAI.message_item), on_reply!)?
		Ok(id)
	}

	reply_json : Reply -> Str
	reply_json = |reply| Json.to_str(OpenAI.replay_item(reply))
}

run_turn! : Str, Str, Str, List(OpenAI.InputItem), Core.OnReply => Try({}, Str)
run_turn! = |key, id, workspace, input, on_reply!| {
	replies = OpenAI.send!(key, "gpt-6.2-sol", input, Tools.definitions).map_err(|error| "${open_ai_message(error)}\nsession_id: ${id}")?
	var $outputs = []
	for reply in replies {
		match reply {
			Text(text) => Session.append_reply!(id, text).map_err(|error| reply_error_message(id, error))?
			ToolCall(call) => {
				Session.append_tool_record!(id, Call(call)).map_err(|error| tool_record_error_message(id, error))?
				output = Tools.run!(workspace, call.name, call.arguments).map_err(|error| "${tool_error_message(call.call_id, error)}\nsession_id: ${id}")?
				result = { call_id: call.call_id, name: call.name, output }
				Session.append_tool_record!(id, Result(result)).map_err(|error| tool_record_error_message(id, error))?
				$outputs = $outputs.append(OpenAI.tool_output(result.call_id, result.output))
			}
			Reasoning(_) => {}
		}
		on_reply!(reply)
	}
	if $outputs.is_empty() {
		Ok({})
	} else {
		run_turn!(key, id, workspace, input.concat(replies.map(OpenAI.replay_item)).concat($outputs), on_reply!)
	}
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

tool_error_message : Str, Tools.Error -> Str
tool_error_message = |call_id, error| match error {
	UnknownTool(name) => "Unknown tool: ${name}"
	InvalidArguments => "Invalid arguments for tool call ${call_id}"
}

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
