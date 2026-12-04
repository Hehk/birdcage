import pf.Task
import pf.Stderr
import RouterAgent
import Session
import Storage
import WorkerAgent

Core := [].{
	open_storage! : () => Try(Storage, Str)
	open_storage! = || Session.open_storage!().map_err(
		|error| match error {
			StateDirectoryFailed(reason) => state_directory_message(reason)
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${io.detail}"
			LockStorageFailed({ directory, error: lock_error }) => match lock_error.kind {
				WouldBlock => "Another Birdcage server owns the state directory: ${directory}"
				_ => "Could not lock state directory ${directory}: ${lock_error.detail}"
			}
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	list_sessions! : Storage => Try(List(Str), Str)
	list_sessions! = |storage| storage.list_sessions!().map_err(Storage.error_message)

	list_chat! : Storage => Try(List(Storage.ChatEvent), Str)
	list_chat! = |storage| storage.list_chat!().map_err(Storage.error_message)

	submit_message! : Storage, Str => Try(Str, Str)
	submit_message! = |storage, message| storage.append_user_message!(message).map_err(|error| "Could not save message: ${Storage.error_message(error)}")

	submit_session_message! : Storage, Str, Str => Try(Str, [UnknownSession, SubmitFailed(Str)])
	submit_session_message! = |storage, id, message| {
		if !Session.is_session_id(id) {
			return Err(UnknownSession)
		}
		storage.append_session_message!(id, message).map_err(
			|error| match error {
				NotFound => UnknownSession
				_ => SubmitFailed(Storage.error_message(error))
			},
		)
	}

	fail_interrupted_turns! : Storage => Try({}, Str)
	fail_interrupted_turns! = |storage| {
		# TODO: Support explicit resumption from a safe checkpoint without replaying tools.
		turns = storage.interrupted_turns!().map_err(|error| "Could not inspect interrupted turns: ${Storage.error_message(error)}")?
		for { session_id, turn_id } in turns {
			failure = "Turn ${turn_id} in session ${session_id} failed because the server was interrupted. It was not retried."
			storage.record_turn_update!(turn_id, failure, failure).map_err(|error| "Could not mark interrupted turn ${turn_id} as failed: ${Storage.error_message(error)}")?
		}
		Ok({})
	}

	recoverable_sources! = |storage| storage.recoverable_sources!().map_err(Storage.error_message)

	process_message! : Storage, Str, Str => Try({}, Str)
	process_message! = |storage, key, id| {
		inputs = RouterAgent.route_source!(storage, key, id)?
		for input in inputs {
			# TODO (DEFERRED): Handle worker dispatch rejection after POST /message returns 202.
			# The receipt reserves a routing slot, not a slot for each worker assignment.
			# If the queue fills after routing commits, earlier siblings may still run,
			# but the rejected input and any later siblings stay queued until startup recovery.
			# Revisit whether to retry dispatch in-process or reserve all worker slots before acceptance.
			# Do not reroute the source message or replay a claimed turn.
			scheduled = Task.run!(|| process_input!(storage, key, id, input))
			expect scheduled.is_ok()
			scheduled.map_err(|detail| "Could not schedule worker input ${input.event_id}: ${detail}")?
		}
		Ok({})
	}

}

process_input! : Storage, Str, Str, Storage.QueuedInput => {}
process_input! = |storage, key, source, input| Task.exclusive!(
	input.session_id,
	|| match WorkerAgent.run!(storage, input, WorkerAgent.live(key), |completion| RouterAgent.completion_update!(key, completion)) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Message ${source}: ${detail}")
	},
)

state_directory_message : Session.DirectoryError -> Str
state_directory_message = |error| match error {
	NoStateDirectory => "No state directory: set XDG_STATE_HOME or HOME"
	InvalidHomePath => "HOME is not an absolute path"
}
