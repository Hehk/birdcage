import pf.Env
import pf.File
import Storage
import Uuid

Session := [].{
	DirectoryError : [NoStateDirectory, InvalidHomePath]
	Message : { role : Str, content : Str }
	Conversation : { id : Str, workspace : Str, messages : List(Message) }
	ToolCall : { call_id : Str, name : Str, arguments : Str }
	ToolResult : { call_id : Str, name : Str, output : Str }
	ToolRecord : [Call(ToolCall), Result(ToolResult)]

	open_storage! : () => Try(Storage, [StateDirectoryFailed(DirectoryError), CreateStorageDirectoryFailed(File.Error), OpenStorageFailed(Storage.Error)])
	open_storage! = || {
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		File.create_dir_all!(directory).map_err(|error| CreateStorageDirectoryFailed(error))?
		Storage.open!(database_path(directory)).map_err(|error| OpenStorageFailed(error))
	}

	create! : Storage => Try(Conversation, [RandomFailure(Str), StateDirectoryFailed(DirectoryError), CreateWorkspaceFailed(File.Error), CreateSessionFailed(Storage.Error)])
	create! = |storage| {
		id = Uuid.v4!().map_err(|RandomFailure(detail)| RandomFailure(detail))?
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		workspace = ensure_workspace!(directory, id).map_err(|error| CreateWorkspaceFailed(error))?
		storage.add_session!(id).map_err(|error| CreateSessionFailed(error))?
		Ok({ id, workspace, messages: [] })
	}

	continue! : Storage, Str => Try(Conversation, [InvalidSessionId, StateDirectoryFailed(DirectoryError), ReadSessionFailed(Storage.Error), BadEvent(U64), CreateWorkspaceFailed(File.Error)])
	continue! = |storage, id| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		events = storage.load_events!(id).map_err(|error| ReadSessionFailed(error))?
		history = decode_history(id, events)?
		workspace = ensure_workspace!(directory, id).map_err(|error| CreateWorkspaceFailed(error))?
		Ok({ id, workspace, messages: history })
	}

	start_turn! : Storage, Str, Str => Try(Str, Storage.Error)
	start_turn! = |storage, id, message| {
		payload = Json.to_str({ session_id: id, type: "message_received", content: message })
		storage.start_turn!(id, message, payload)
	}

	append_reply! : Storage, Str, Str => Try({}, [InvalidSessionId, AppendReplyFailed(Storage.Error)])
	append_reply! = |storage, id, reply| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		event = message_event(id, { role: "assistant", content: reply })
		storage.append_events!(id, [event]).map_err(|error| AppendReplyFailed(error))
	}

	append_tool_record! : Storage, Str, ToolRecord => Try({}, [InvalidSessionId, AppendToolRecordFailed(Storage.Error)])
	append_tool_record! = |storage, id, record| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		event = tool_event(id, record)
		storage.append_events!(id, [event]).map_err(|error| AppendToolRecordFailed(error))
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

is_session_id : Str -> Bool
is_session_id = |id| {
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

expect is_session_id("00000000-0000-4000-8000-000000000000") and !is_session_id("00000000-0000-4000-8000-00000000000g") and !is_session_id("unrelated")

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

message_event : Str, Session.Message -> Str
message_event = |id, { role, content }| Json.to_str({ session_id: id, role, content })

tool_event : Str, Session.ToolRecord -> Str
tool_event = |id, record| match record {
	Call({ call_id, name, arguments }) => Json.to_str({ session_id: id, type: "tool_call", call_id, name, arguments })
	Result({ call_id, name, output }) => Json.to_str({ session_id: id, type: "tool_result", call_id, name, output })
}

decode_message : Str, Str -> Try([Chat(Session.Message), ToolRecord], [InvalidRecord])
decode_message = |id, line| {
	parsed : Try({ session_id : Str, type ?: Str, role ?: Str, content ?: Str, call_id ?: Str, name ?: Str, arguments ?: Str, output ?: Str }, _)
	parsed = Json.parse(line)
	record = parsed.map_err(|_| InvalidRecord)?
	if record.session_id != id {
		return Err(InvalidRecord)
	}
	match record.?type {
		Ok("message_received") => {
			content = record.?content.map_err(|_| InvalidRecord)?
			Ok(Chat({ role: "user", content }))
		}
		Ok("tool_call") => match (record.?call_id, record.?name, record.?arguments) {
			(Ok(_), Ok(_), Ok(_)) => Ok(ToolRecord)
			_ => Err(InvalidRecord)
		}
		Ok("tool_result") => match (record.?call_id, record.?name, record.?output) {
			(Ok(_), Ok(_), Ok(_)) => Ok(ToolRecord)
			_ => Err(InvalidRecord)
		}
		Ok(_) => Err(InvalidRecord)
		Err(_) => {
			role = record.?role.map_err(|_| InvalidRecord)?
			content = record.?content.map_err(|_| InvalidRecord)?
			if role == "user" or role == "assistant" {
				Ok(Chat({ role, content }))
			} else {
				Err(InvalidRecord)
			}
		}
	}
}

decode_history : Str, List(Str) -> Try(List(Session.Message), [BadEvent(U64)])
decode_history = |id, events| {
	var $messages = []
	var $event_number = 1
	for event in events {
		record = decode_message(id, event).map_err(|_| BadEvent($event_number))?
		match record {
			Chat(message) => {
				$messages = $messages.append(message)
			}
			ToolRecord => {}
		}
		$event_number = $event_number + 1
	}
	Ok($messages)
}

expect {
	opening = message_event("id", { role: "user", content: "hello" })
	call = tool_event("id", Call({ call_id: "call_1", name: "echo", arguments: "{\"text\":\"hello\"}" }))
	result = tool_event("id", Result({ call_id: "call_1", name: "echo", output: "hello\nworld" }))
	decoded_call : Try({ session_id : Str, type : Str, call_id : Str, name : Str, arguments : Str }, _)
	decoded_call = Json.parse(call)
	decoded_result : Try({ session_id : Str, type : Str, call_id : Str, name : Str, output : Str }, _)
	decoded_result = Json.parse(result)
	decoded_call == Ok({ session_id: "id", type: "tool_call", call_id: "call_1", name: "echo", arguments: "{\"text\":\"hello\"}" }) and
		decoded_result == Ok({ session_id: "id", type: "tool_result", call_id: "call_1", name: "echo", output: "hello\nworld" }) and
			decode_history("id", [opening, call, result]) == Ok([{ role: "user", content: "hello" }]) and
				decode_history("id", [opening, "{\"session_id\":\"id\",\"type\":\"tool_result\",\"call_id\":\"call_1\",\"name\":\"echo\"}"]) == Err(BadEvent(2))
}

expect decode_history("id", []) == Ok([])
expect decode_history("id", ["{\"session_id\":\"id\",\"type\":\"message_received\",\"content\":\"task\"}"]) == Ok([{ role: "user", content: "task" }])
expect decode_history("id", ["bad", "partial"]) == Err(BadEvent(1))

expect {
	contents = [message_event("test-id", { role: "user", content: "hello" }), message_event("test-id", { role: "assistant", content: "hi\nthere" })]
	decode_history("test-id", contents) == Ok([{ role: "user", content: "hello" }, { role: "assistant", content: "hi\nthere" }]) and
		decode_history("different-id", contents) == Err(BadEvent(1)) and
			decode_history("test-id", contents.append("{\"partial")) == Err(BadEvent(3))
}

expect {
	message = "first line\n\"second line\""
	event = message_event("test-id", { role: "user", content: message })
	parsed : Try({ session_id : Str, role : Str, content : Str }, _)
	parsed = Json.parse(event)
	parsed == Ok({ session_id: "test-id", role: "user", content: message })
}
