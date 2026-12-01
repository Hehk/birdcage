import RouterAgent
import Session
import Storage
import Uuid
import WorkerAgent

Core := [].{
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

	message! : Storage, Str, Str => Try(Str, Str)
	message! = |storage, key, message| {
		decision = RouterAgent.route!(storage, key, message).map_err(|error| "Could not route message: ${Str.inspect(error)}")?
		{ reply, instructions } = match decision {
			Clarify(question) => { reply: question, instructions: [] }
			Route({ acknowledgment, instructions: assignments }) => {
				var $instructions = []
				for { target, text } in assignments {
					instruction = match target {
						Existing(session_id) => { session_id, create_session: False, text }
						New => {
							session_id = Uuid.v4!().map_err(|RandomFailure(detail)| "Could not generate session ID: ${detail}")?
							{ session_id, create_session: True, text }
						}
					}
					$instructions = $instructions.append(instruction)
				}
				{ reply: acknowledgment, instructions: $instructions }
			}
		}
		storage.queue_route!(message, reply, instructions).map_err(|error| "Could not save router decision: ${Storage.error_message(error)}")?
		Ok(reply)
	}

	message_session! : Storage, Str, Str, Str, WorkerAgent.OnReply => Try(Outcome, Str)
	message_session! = |storage, key, id, message, on_reply!| {
		{ workspace, messages, id: _ } = Session.continue!(storage, id).map_err(|error| continue_session_message(id, error))?
		turn = Session.start_turn!(storage, id, message).map_err(|error| "Could not record input for session ${id}: ${Storage.error_message(error)}")?
		input = { id, workspace, messages: messages.append({ role: "user", content: message }) }
		answer = WorkerAgent.run!(storage, input, WorkerAgent.live(key), on_reply!)?
		storage.record_turn_answer!(turn, answer).map_err(|error| "Could not record answer for session ${id}: ${Storage.error_message(error)}")?
		Ok({ id, answer })
	}
}

continue_session_message = |id, error| match error {
	InvalidSessionId => "Invalid session ID"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	ReadSessionFailed(NotFound) => "Session not found: ${id}"
	ReadSessionFailed(storage) => "Could not read session ${id}: ${Storage.error_message(storage)}"
	CreateWorkspaceFailed(io) => "Could not create workspace for session ${id}: ${io.detail}"
}

state_directory_message : Session.DirectoryError -> Str
state_directory_message = |error| match error {
	NoStateDirectory => "No state directory: set XDG_STATE_HOME or HOME"
	InvalidHomePath => "HOME is not an absolute path"
}
