import Session
import Storage
import WorkerAgent

Core := [].{
	SessionTarget : [New, Existing(Str)]
	Outcome : { id : Str, answer : Str }

	open_storage! : () => Try(Storage, Str)
	open_storage! = || Session.open_storage!().map_err(
		|error| match error {
			StateDirectoryFailed(reason) => state_directory_message(reason)
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${io.detail}"
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	close_storage! : Storage => Try({}, Str)
	close_storage! = |storage| storage.close!().map_err(|error| "Could not close session storage: ${Storage.error_message(error)}")

	list_sessions! : Storage => Try(List(Str), Str)
	list_sessions! = |storage| storage.list_sessions!().map_err(Storage.error_message)

	message! : Storage, Str, SessionTarget, Str, WorkerAgent.OnReply => Try(Outcome, Str)
	message! = |storage, key, target, message, on_reply!| {
		conversation = match target {
			New => Session.create!(storage, message).map_err(create_session_message)
			Existing(id) => Session.continue!(storage, id, message).map_err(|error| continue_session_message(id, error))
		}?
		answer = WorkerAgent.run!(storage, conversation, WorkerAgent.live(key), on_reply!)?
		Ok({ id: conversation.id, answer })
	}
}

create_session_message = |error| match error {
	RandomFailure(reason) => "Could not generate session ID: ${reason}"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	CreateWorkspaceFailed(io) => "Could not create session workspace: ${io.detail}"
	CreateSessionFailed(storage) => "Could not create session: ${Storage.error_message(storage)}"
}

continue_session_message = |id, error| match error {
	InvalidSessionId => "Invalid session ID"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	ReadSessionFailed(NotFound) => "Session not found: ${id}"
	ReadSessionFailed(storage) => "Could not read session ${id}: ${Storage.error_message(storage)}"
	BadEvent(event) => "Invalid history for session ${id} at event ${Str.inspect(event)}"
	CreateWorkspaceFailed(io) => "Could not create workspace for session ${id}: ${io.detail}"
	AppendMessageFailed(storage) => "Could not save message for session ${id}: ${Storage.error_message(storage)}"
}

state_directory_message : Session.DirectoryError -> Str
state_directory_message = |error| match error {
	NoStateDirectory => "No state directory: set XDG_STATE_HOME or HOME"
	InvalidHomePath => "HOME is not an absolute path"
}
