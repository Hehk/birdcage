
import pf.File
import Storage

Session := [].{

	Message : Storage.Message
	Conversation : { id : Str, workspace : Str, messages : List(Message) }
	ToolCall : { call_id : Str, name : Str, arguments : Str }
	ToolResult : { call_id : Str, name : Str, output : Str }
	ToolRecord : [Call(ToolCall), Result(ToolResult)]

	is_session_id : Str -> Bool
	is_session_id = valid_session_id

	open_storage! : Str => Try(Storage, [CreateStorageDirectoryFailed(File.Error), LockStorageFailed({ directory : Str, error : File.Error }), OpenStorageFailed(Storage.Error)])
	open_storage! = |directory| {
		File.create_dir_all!(directory).map_err(|error| CreateStorageDirectoryFailed(error))?
		File.lock_until_exit!("${directory}/server.lock").map_err(|error| LockStorageFailed({ directory, error }))?
		Storage.open!(directory).map_err(|error| OpenStorageFailed(error))
	}

	continue! : Storage, Str => Try(Conversation, [InvalidSessionId, ReadSessionFailed(Storage.Error), CreateWorkspaceFailed(File.Error)])
	continue! = |storage, id| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		history = storage.load_messages!(id).map_err(|error| ReadSessionFailed(error))?
		workspace = ensure_workspace!(storage.sessions_directory(), id).map_err(|error| CreateWorkspaceFailed(error))?
		Ok({ id, workspace, messages: history })
	}

	append_reply! : Storage, Str, Str, Str => Try({}, [InvalidSessionId, AppendReplyFailed(Storage.Error)])
	append_reply! = |storage, id, turn, reply| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		storage.append_event!(id, turn, Assistant(reply)).map_err(|error| AppendReplyFailed(error))
	}

	append_tool_record! : Storage, Str, Str, ToolRecord => Try({}, [InvalidSessionId, AppendToolRecordFailed(Storage.Error)])
	append_tool_record! = |storage, id, turn, record| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		event : Storage.Event
		event = match record {
			Call({ name, call_id, arguments }) => ToolCall({ tool: name, call_id, arguments })
			Result({ name, call_id, output }) => ToolResult({ tool: name, call_id, content: output })
		}
		storage.append_event!(id, turn, event).map_err(|error| AppendToolRecordFailed(error))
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
