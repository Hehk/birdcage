import pf.Task
import pf.Stderr
import RouterAgent
import Session
import Storage
import WorkerAgent
import Codemode

Core := [].{
	open_storage! : Str => Try(Storage, Str)
	open_storage! = |sessions_directory| Session.open_storage!(sessions_directory).map_err(
		|error| match error {

			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${io.detail}"
			LockStorageFailed({ directory, error: lock_error }) => match lock_error.kind {
				WouldBlock => "Another Birdcage server owns the state directory: ${directory}"
				_ => "Could not lock state directory ${directory}: ${lock_error.detail}"
			}
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	SessionInfo : Storage.SessionInfo
	SessionCursor : Storage.SessionCursor
	AuditEvent : Storage.AuditEvent
	SessionError : [UnknownSession, ReadOnlySession, SessionStorageFailed(Str)]

	router_session : SessionInfo
	router_session = Storage.router_session

	list_sessions! : Storage, SessionCursor, U64 => Try(List({ session : SessionInfo, activity : Str }), SessionError)
	list_sessions! = |storage, after, limit| storage.list_sessions!(after, limit.to_str()).map_err(session_error)

	session_detail! : Storage, Str, Str, U64 => Try({ session : SessionInfo, events : List(AuditEvent) }, SessionError)
	session_detail! = |storage, id, after, limit| {
		session = storage.session_info!(id).map_err(session_error)?
		events = storage.session_events!(id, after, limit.to_str()).map_err(session_error)?
		Ok({ session, events })
	}

	rename_session! : Storage, Str, Str => Try(SessionInfo, SessionError)
	rename_session! = |storage, id, title| if id == router_session.id {
		Err(ReadOnlySession)
	} else {
		storage.rename_session!(id, title).map_err(session_error)
	}

	delete_session! : Storage, Str => Try({}, SessionError)
	delete_session! = |storage, id| if id == router_session.id {
		Err(ReadOnlySession)
	} else {
		storage.delete_session!(id).map_err(session_error)
	}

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

	recover_interrupted_turns! : Storage, Str => Try({}, Str)
	recover_interrupted_turns! = |storage, openai_api_key| {
		Codemode.retry_cleanups!(storage)
		turns = storage.interrupted_turns!().map_err(|error| "Could not inspect interrupted turns: ${Storage.error_message(error)}")?
		for { session_id, turn_id } in turns {
			saved = storage.worker_checkpoint!(turn_id).map_err(Storage.error_message)?
			match saved {
				[state] => {
					instruction = storage.opening_for_turn!(session_id, turn_id).map_err(Storage.error_message)?
					WorkerAgent.resume!(storage, session_id, { turn_id, text: instruction }, state, WorkerAgent.live(openai_api_key), |completion| RouterAgent.completion_update!(openai_api_key, completion))?
				}
				[] => {
					failure = "Turn ${turn_id} in session ${session_id} failed because the server was interrupted. It was not retried."
					storage.record_turn_update!(turn_id, failure, failure).map_err(|error| "Could not mark interrupted turn ${turn_id} as failed: ${Storage.error_message(error)}")?
				}
				_ => return Err("Invalid worker checkpoint count")
			}
		}
		Ok({})
	}

	recoverable_sources! = |storage| storage.recoverable_sources!().map_err(Storage.error_message)

	process_message! : Storage, Str, Str => Try({}, Str)
	process_message! = |storage, openai_api_key, id| {
		inputs = RouterAgent.route_source!(storage, openai_api_key, id)?
		for input in inputs {
			# TODO (DEFERRED): Handle worker dispatch rejection after POST /message returns 202.
			# The receipt reserves a routing slot, not a slot for each worker assignment.
			# If the queue fills after routing commits, earlier siblings may still run,
			# but the rejected input and any later siblings stay queued until startup recovery.
			# Revisit whether to retry dispatch in-process or reserve all worker slots before acceptance.
			# Do not reroute the source message or replay a claimed turn.
			scheduled = Task.run!(|| process_input!(storage, openai_api_key, id, input))
			expect scheduled.is_ok()
			scheduled.map_err(|detail| "Could not schedule worker input ${input.event_id}: ${detail}")?
		}
		Ok({})
	}

}

session_error : Storage.Error -> Core.SessionError
session_error = |error| match error {
	NotFound => UnknownSession
	_ => SessionStorageFailed(Storage.error_message(error))
}

process_input! : Storage, Str, Str, Storage.QueuedInput => {}
process_input! = |storage, openai_api_key, source, input| Task.exclusive!(
	input.session_id,
	|| match WorkerAgent.run!(storage, input, WorkerAgent.live(openai_api_key), |completion| RouterAgent.completion_update!(openai_api_key, completion)) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Message ${source}: ${detail}")
	},
)
