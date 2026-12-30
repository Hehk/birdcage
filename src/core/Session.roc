
import pf.File
import Storage
import Migrations
import uuid.Uuid

Session := [].{

	workspace : Storage, Str -> Str
	workspace = |storage, id| "${storage.sessions_directory()}/${id}/workspace"

	open_storage! : Str, Migrations.Target => Try(Storage, [CreateStorageDirectoryFailed(File.DirectoryError), LockStorageFailed({ directory : Str, error : File.LockError }), OpenStorageFailed(Storage.Error)])
	open_storage! = |directory, target| {
		File.create_dir_all!(directory).map_err(|error| CreateStorageDirectoryFailed(error))?
		File.lock_until_exit!("${directory}/server.lock").map_err(|error| LockStorageFailed({ directory, error }))?
		Storage.open!(directory, target).map_err(|error| OpenStorageFailed(error))
	}

	prepare_workspace! : Storage, Str => Try({}, [InvalidSessionId, CreateWorkspaceFailed(File.DirectoryError)])
	prepare_workspace! = |storage, id| {
		if !Uuid.is_canonical(id) {
			return Err(InvalidSessionId)
		}
		File.create_dir_all!(workspace(storage, id)).map_err(|error| CreateWorkspaceFailed(error))
	}

}
