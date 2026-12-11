
import pf.File
import Storage
import Migrations

Session := [].{

	Message : Storage.Message
	Conversation : { workspace : Str, messages : List(Message) }
	is_session_id : Str -> Bool
	is_session_id = valid_session_id

	open_storage! : Str, Migrations.Target => Try(Storage, [CreateStorageDirectoryFailed(File.Error), LockStorageFailed({ directory : Str, error : File.Error }), OpenStorageFailed(Storage.Error)])
	open_storage! = |directory, target| {
		File.create_dir_all!(directory).map_err(|error| CreateStorageDirectoryFailed(error))?
		File.lock_until_exit!("${directory}/server.lock").map_err(|error| LockStorageFailed({ directory, error }))?
		Storage.open!(directory, target).map_err(|error| OpenStorageFailed(error))
	}

	continue! : Storage, Str, Str => Try(Conversation, [InvalidSessionId, ReadSessionFailed(Storage.Error), CreateWorkspaceFailed(File.Error)])
	continue! = |storage, id, turn| {
		if !is_session_id(id) {
			return Err(InvalidSessionId)
		}
		history = storage.prior_messages!(id, turn).map_err(|error| ReadSessionFailed(error))?
		workspace = ensure_workspace!(storage.sessions_directory(), id).map_err(|error| CreateWorkspaceFailed(error))?
		Ok({ workspace, messages: history })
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
