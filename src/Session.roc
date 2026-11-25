import pf.Env
import pf.File
import Uuid

Session := [].{
	DirectoryError : [NoStateDirectory, InvalidHomePath]
	Message : { role : Str, content : Str }
	Conversation : { id : Str, workspace : Str, messages : List(Message) }
	ToolCall : { call_id : Str, name : Str, arguments : Str }
	ToolResult : { call_id : Str, name : Str, output : Str }
	ToolRecord : [Call(ToolCall), Result(ToolResult)]

	create! : Str => Try(Conversation, [RandomFailure(Str), StateDirectoryFailed(DirectoryError), CreateWorkspaceFailed(File.Error), CreateSessionFailed(File.Error)])
	create! = |message| {
		id = Uuid.v4!().map_err(|RandomFailure(detail)| RandomFailure(detail))?
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		workspace = ensure_workspace!(directory, id).map_err(|error| CreateWorkspaceFailed(error))?
		user_message = { role: "user", content: message }
		File.create_new!(session_path(directory, id), message_line(id, user_message)).map_err(|error| CreateSessionFailed(error))?
		Ok({ id, workspace, messages: [user_message] })
	}

	continue! : Str, Str => Try(Conversation, [InvalidSessionId, StateDirectoryFailed(DirectoryError), ReadSessionFailed(File.Error), BadLine(U64), CreateWorkspaceFailed(File.Error), AppendMessageFailed(File.Error)])
	continue! = |id, message| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		path = session_path(directory, id)
		contents = File.read!(path).map_err(|error| ReadSessionFailed(error))?
		history = decode_history(id, contents)?
		workspace = ensure_workspace!(directory, id).map_err(|error| CreateWorkspaceFailed(error))?
		user_message = { role: "user", content: message }
		File.append!(path, message_line(id, user_message)).map_err(|error| AppendMessageFailed(error))?
		Ok({ id, workspace, messages: history.append(user_message) })
	}

	append_reply! : Str, Str => Try({}, [InvalidSessionId, StateDirectoryFailed(DirectoryError), AppendReplyFailed(File.Error)])
	append_reply! = |id, reply| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		File.append!(session_path(directory, id), message_line(id, { role: "assistant", content: reply })).map_err(|error| AppendReplyFailed(error))
	}

	append_tool_record! : Str, ToolRecord => Try({}, [InvalidSessionId, StateDirectoryFailed(DirectoryError), AppendToolRecordFailed(File.Error)])
	append_tool_record! = |id, record| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		File.append!(session_path(directory, id), tool_line(id, record)).map_err(|error| AppendToolRecordFailed(error))
	}

	list! : () => Try(List(Str), [StateDirectoryFailed(DirectoryError), ListSessionsFailed(File.Error)])
	list! = || {
		directory = directory!().map_err(|error| StateDirectoryFailed(error))?
		match File.list_directories!(directory) {
			Ok(names) => {
				var $ids = []
				for id in names {
					if is_session_id(id) {
						files = File.list_files!(session_directory(directory, id)).map_err(|error| ListSessionsFailed(error))?
						if files.contains("transcript.jsonl") {
							$ids = $ids.append(id)
						}
					}
				}
				Ok($ids)
			}
			Err(error) => if error.kind == NotFound {
				Ok([])
			} else {
				Err(ListSessionsFailed(error))
			}
		}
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

session_path : Str, Str -> Str
session_path = |directory, id| "${session_directory(directory, id)}/transcript.jsonl"

message_line : Str, Session.Message -> Str
message_line = |id, { role, content }| Json.to_str({ session_id: id, role, content }).concat("\n")

tool_line : Str, Session.ToolRecord -> Str
tool_line = |id, record| {
	json = match record {
		Call({ call_id, name, arguments }) => Json.to_str({ session_id: id, type: "tool_call", call_id, name, arguments })
		Result({ call_id, name, output }) => Json.to_str({ session_id: id, type: "tool_result", call_id, name, output })
	}
	json.concat("\n")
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

decode_history : Str, Str -> Try(List(Session.Message), [BadLine(U64)])
decode_history = |id, contents| {
	(records, tail) = match contents.split_on("\n") {
		[.. as complete, last] => (complete, last)
		[] => return Err(BadLine(1))
	}
	var $messages = []
	var $line_number = 1
	for line in records {
		record = decode_message(id, line).map_err(|_| BadLine($line_number))?
		match record {
			Chat(message) => {
				$messages = $messages.append(message)
			}
			ToolRecord => {}
		}
		$line_number = $line_number + 1
	}
	if tail.is_empty() and !$messages.is_empty() {
		Ok($messages)
	} else {
		Err(BadLine($line_number))
	}
}

expect {
	opening = message_line("id", { role: "user", content: "hello" })
	call = tool_line("id", Call({ call_id: "call_1", name: "echo", arguments: "{\"text\":\"hello\"}" }))
	result = tool_line("id", Result({ call_id: "call_1", name: "echo", output: "hello\nworld" }))
	decoded_call : Try({ session_id : Str, type : Str, call_id : Str, name : Str, arguments : Str }, _)
	decoded_call = Json.parse(call)
	decoded_result : Try({ session_id : Str, type : Str, call_id : Str, name : Str, output : Str }, _)
	decoded_result = Json.parse(result)
	decoded_call == Ok({ session_id: "id", type: "tool_call", call_id: "call_1", name: "echo", arguments: "{\"text\":\"hello\"}" }) and
		decoded_result == Ok({ session_id: "id", type: "tool_result", call_id: "call_1", name: "echo", output: "hello\nworld" }) and
			decode_history("id", opening.concat(call).concat(result)) == Ok([{ role: "user", content: "hello" }]) and
				decode_history("id", opening.concat("{\"session_id\":\"id\",\"type\":\"tool_result\",\"call_id\":\"call_1\",\"name\":\"echo\"}\n")) == Err(BadLine(2))
}

expect decode_history("id", "") == Err(BadLine(1))
expect decode_history("id", "bad\npartial") == Err(BadLine(1))
expect decode_history("id", "{\"session_id\":\"id\",\"role\":\"user\",\"content\":\"hi\"}") == Err(BadLine(1))

expect {
	contents = message_line("test-id", { role: "user", content: "hello" }).concat(message_line("test-id", { role: "assistant", content: "hi\nthere" }))
	decode_history("test-id", contents) == Ok([{ role: "user", content: "hello" }, { role: "assistant", content: "hi\nthere" }]) and
		decode_history("different-id", contents) == Err(BadLine(1)) and
			decode_history("test-id", contents.concat("{\"partial")) == Err(BadLine(3))
}

expect {
	message = "first line\n\"second line\""
	line = message_line("test-id", { role: "user", content: message })
	parsed : Try({ session_id : Str, role : Str, content : Str }, _)
	parsed = Json.parse(line)
	parsed == Ok({ session_id: "test-id", role: "user", content: message }) and line.split_on("\n").len() == 2
}
