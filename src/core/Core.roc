import OpenAI
import Session
import Storage
import Tools

Core := [].{
	SessionTarget : [New, Existing(Str)]
	Reply : OpenAI.Reply
	OnReply : Reply => {}

	open_storage! : () => Try(Storage, Str)
	open_storage! = || Session.open_storage!().map_err(
		|error| match error {
			StateDirectoryFailed(reason) => state_directory_message(reason)
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${io.detail}"
			OpenStorageFailed(storage) => "Could not open session storage: ${storage_message(storage)}"
		},
	)

	close_storage! : Storage => Try({}, Str)
	close_storage! = |storage| storage.close!().map_err(|error| "Could not close session storage: ${storage_message(error)}")

	list_sessions! : Storage => Try(List(Str), Str)
	list_sessions! = |storage| storage.list_sessions!().map_err(storage_message)

	message! : Storage, Str, SessionTarget, Str, OnReply => Try(Str, Str)
	message! = |storage, key, target, message, on_reply!| {
		conversation = match target {
			New => Session.create!(storage, message).map_err(create_session_message)
			Existing(id) => Session.continue!(storage, id, message).map_err(|error| continue_session_message(id, error))
		}?
		{ id, workspace, messages } = conversation
		run_turn!(storage, key, id, workspace, messages.map(OpenAI.message_item), on_reply!)?
		Ok(id)
	}

	reply_json : Reply -> Str
	reply_json = |reply| Json.to_str(OpenAI.replay_item(reply))
}

run_turn! : Storage, Str, Str, Str, List(OpenAI.InputItem), Core.OnReply => Try({}, Str)
run_turn! = |storage, key, id, workspace, input, on_reply!| {
	replies = OpenAI.send!(key, "gpt-6.2-sol", input, Tools.definitions).map_err(|error| "${open_ai_message(error)}\nsession_id: ${id}")?
	var $outputs = []
	for reply in replies {
		match reply {
			Text(text) => Session.append_reply!(storage, id, text).map_err(|error| reply_error_message(id, error))?
			ToolCall(call) => {
				Session.append_tool_record!(storage, id, Call(call)).map_err(|error| tool_record_error_message(id, error))?
				output = Tools.run!(workspace, call.name, call.arguments).map_err(|error| "${tool_error_message(call.call_id, error)}\nsession_id: ${id}")?
				result = { call_id: call.call_id, name: call.name, output }
				Session.append_tool_record!(storage, id, Result(result)).map_err(|error| tool_record_error_message(id, error))?
				$outputs = $outputs.append(OpenAI.tool_output(result.call_id, result.output))
			}
			Reasoning(_) => {}
		}
		on_reply!(reply)
	}
	if $outputs.is_empty() {
		Ok({})
	} else {
		run_turn!(storage, key, id, workspace, input.concat(replies.map(OpenAI.replay_item)).concat($outputs), on_reply!)
	}
}

reply_error_message = |id, error| {
	detail = match error {
		InvalidSessionId => "Invalid session ID"
		AppendReplyFailed(storage) => storage_message(storage)
	}
	"Could not save reply for session ${id}: ${detail}"
}

tool_record_error_message = |id, error| {
	detail = match error {
		InvalidSessionId => "Invalid session ID"
		AppendToolRecordFailed(storage) => storage_message(storage)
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
	CreateSessionFailed(storage) => "Could not create session: ${storage_message(storage)}"
}

continue_session_message = |id, error| match error {
	InvalidSessionId => "Invalid session ID"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	ReadSessionFailed(NotFound) => "Session not found: ${id}"
	ReadSessionFailed(storage) => "Could not read session ${id}: ${storage_message(storage)}"
	BadEvent(event) => "Invalid history for session ${id} at event ${Str.inspect(event)}"
	CreateWorkspaceFailed(io) => "Could not create workspace for session ${id}: ${io.detail}"
	AppendMessageFailed(storage) => "Could not save message for session ${id}: ${storage_message(storage)}"
}

storage_message : Storage.Error -> Str
storage_message = |error| match error {
	NotFound => "Session not found"
	UnexpectedRow => "Unexpected SQLite row"
	DatabaseFailed(InvalidConnection) => "Invalid SQLite connection"
	DatabaseFailed(InvalidStatement) => "Invalid SQLite statement"
	DatabaseFailed(SqliteError({ code, detail })) => "SQLite ${Str.inspect(code)}: ${detail}"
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
