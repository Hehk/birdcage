import pf.Env
import pf.File
import Storage
import Uuid

Session := [].{
	DirectoryError : [NoStateDirectory, InvalidHomePath]
	Message : Storage.Message
	Conversation : { id : Str, workspace : Str, messages : List(Message) }
	ToolCall : { call_id : Str, name : Str, arguments : Str }
	ToolResult : { call_id : Str, name : Str, output : Str }
	ToolRecord : [Call(ToolCall), Result(ToolResult)]

	is_session_id : Str -> Bool
	is_session_id = valid_session_id

	open_storage! : () => Try(Storage, [StateDirectoryFailed(DirectoryError), CreateStorageDirectoryFailed(File.Error), OpenStorageFailed(Storage.Error)])
	open_storage! = || {
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		File.create_dir_all!(directory).map_err(|error| CreateStorageDirectoryFailed(error))?
		Storage.open!(database_path(directory)).map_err(|error| OpenStorageFailed(error))
	}

	connect_storage! = || {
		directory = directory!().map_err(|_| "No session storage directory")?
		Storage.connect!(database_path(directory)).map_err(Storage.error_message)
	}

	create! : Storage => Try(Conversation, [RandomFailure(Str), StateDirectoryFailed(DirectoryError), CreateWorkspaceFailed(File.Error), CreateSessionFailed(Storage.Error)])
	create! = |storage| {
		id = Uuid.v4!().map_err(|RandomFailure(detail)| RandomFailure(detail))?
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		workspace = ensure_workspace!(directory, id).map_err(|error| CreateWorkspaceFailed(error))?
		storage.add_session!(id).map_err(|error| CreateSessionFailed(error))?
		Ok({ id, workspace, messages: [] })
	}

	continue! : Storage, Str => Try(Conversation, [InvalidSessionId, StateDirectoryFailed(DirectoryError), ReadSessionFailed(Storage.Error), CreateWorkspaceFailed(File.Error)])
	continue! = |storage, id| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		history = storage.load_messages!(id).map_err(|error| ReadSessionFailed(error))?
		workspace = ensure_workspace!(directory, id).map_err(|error| CreateWorkspaceFailed(error))?
		Ok({ id, workspace, messages: history })
	}

	start_turn! : Storage, Str, Str => Try(Str, Storage.Error)
	start_turn! = |storage, id, message| storage.start_turn!(id, message)

	append_reply! : Storage, Str, Str => Try({}, [InvalidSessionId, AppendReplyFailed(Storage.Error)])
	append_reply! = |storage, id, reply| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		storage.append_event!(id, Assistant(reply)).map_err(|error| AppendReplyFailed(error))
	}

	append_tool_record! : Storage, Str, ToolRecord => Try({}, [InvalidSessionId, AppendToolRecordFailed(Storage.Error)])
	append_tool_record! = |storage, id, record| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		event : Storage.Event
		event = match record {
			Call({ name, call_id, arguments }) => ToolCall({ tool: name, call_id, arguments })
			Result({ name, call_id, output }) => ToolResult({ tool: name, call_id, content: output })
		}
		storage.append_event!(id, event).map_err(|error| AppendToolRecordFailed(error))
	}

}

directory! : () => Try(Str, Session.DirectoryError)
directory! = || {
	match Env.var!("XDG_STATE_HOME") {
		Ok(state) => if state.starts_with("/") {
			return Ok("${state}/birdcage/sessions")
		}
		Err(_) => {}
	}
	match Env.var!("HOME") {
		Ok(home) => if home.starts_with("/") {
			Ok("${home}/.local/state/birdcage/sessions")
		} else {
			Err(InvalidHomePath)
		}
		Err(_) => Err(NoStateDirectory)
	}
}

valid_session_id : Str -> Bool
valid_session_id = |id| {
	bytes = id.to_utf8()
	if bytes.len() != 36 {
		return False
	}
	var $index = 0
	for byte in bytes {
		valid = match $index {
			8 | 13 | 18 | 23 => byte == 45
			_ => (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)
		}
		if !valid {
			return False
		}
		$index = $index + 1
	}
	True
}

expect valid_session_id("00000000-0000-4000-8000-000000000000") and !valid_session_id("00000000-0000-4000-8000-00000000000g") and !valid_session_id("unrelated")

ensure_workspace! : Str, Str => Try(Str, File.Error)
ensure_workspace! = |directory, id| {
	workspace = "${session_directory(directory, id)}/workspace"
	File.create_dir_all!(workspace)?
	Ok(workspace)
}

session_directory : Str, Str -> Str
session_directory = |directory, id| "${directory}/${id}"

database_path : Str -> Str
database_path = |directory| "${directory}/sessions.sqlite3"
