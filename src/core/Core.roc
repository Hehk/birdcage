import pf.Task
import pf.Stderr
import Migrations
import RouterAgent
import Session
import Storage
import WorkerAgent

Core := [].{
	open_storage! : Str, Migrations.Target => Try(Storage, Str)
	open_storage! = |sessions_directory, target| Session.open_storage!(sessions_directory, target).map_err(
		|error| match error {
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${Str.inspect(io)}"
			LockStorageFailed({ directory, error: AlreadyLocked }) => "Another Birdcage server owns the state directory: ${directory}"
			LockStorageFailed({ directory, error: lock_error }) => "Could not lock state directory ${directory}: ${Str.inspect(lock_error)}"
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	migrate! = |directory, target| {
		storage = open_storage!(directory, target)?
		storage.close!().map_err(Storage.error_message)
	}

	Option(a) : Storage.Option(a)
	SessionInfo : Storage.SessionInfo
	SessionCursor : Storage.SessionCursor
	AuditEvent : Storage.AuditEvent
	SessionError : [UnknownSession, ReadOnlySession, SessionStorageFailed(Str)]

	router_session : SessionInfo
	router_session = Storage.router_session

	list_sessions! : Storage, SessionCursor, U64 => Try(List({ session : SessionInfo, activity : I64 }), SessionError)
	list_sessions! = |storage, after, limit| {
		page_size = limit.to_i64_try().map_err(|_| SessionStorageFailed("Invalid session limit"))?
		storage.list_sessions!(after, page_size).map_err(session_error)
	}

	session_detail! : Storage, Str, I64, U64 => Try({ session : SessionInfo, events : List(AuditEvent) }, SessionError)
	session_detail! = |storage, id, after, limit| {
		session = storage.session_info!(id).map_err(session_error)?
		page_size = limit.to_i64_try().map_err(|_| SessionStorageFailed("Invalid session event limit"))?
		events = storage.session_events!(id, after, page_size).map_err(session_error)?
		Ok({ session, events })
	}

	rename_session! : Storage, Str, Option(Str) => Try(SessionInfo, SessionError)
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

	submit_message! : Storage, Str => Try(I64, Str)
	submit_message! = |storage, message| storage.append_user_message!(message).map_err(|error| "Could not save message: ${Storage.error_message(error)}")

	submit_session_message! : Storage, Str, Str => Try(I64, [UnknownSession, SubmitFailed(Str)])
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
		turns = storage.interrupted_turns!().map_err(|error| "Could not inspect interrupted turns: ${Storage.error_message(error)}")?
		for { session_id, turn_id } in turns {
			instruction = storage.opening_for_turn!(session_id, turn_id).map_err(Storage.error_message)?
			WorkerAgent.resume!(storage, session_id, { turn_id, text: instruction }, worker_effects(storage, openai_api_key, session_id))?
		}
		Ok({})
	}

	recoverable_sources! = |storage| storage.recoverable_sources!().map_err(Storage.error_message)

	process_message! : Storage, Str, I64 => {}
	process_message! = |storage, key, id| match route!(storage, key, id) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Message ${id.to_str()}: ${detail}")
	}
}

worker_effects : Storage, Str, Str -> WorkerAgent.Effects
worker_effects = |storage, key, session| WorkerAgent.live(storage, key, session, |id| Task.run!(|| Core.process_message!(storage, key, id)).map_err(Str.inspect))

route! : Storage, Str, I64 => Try({}, Str)
route! = |storage, openai_api_key, id| {
	wake! = |session| WorkerAgent.wake!(storage, session, worker_effects(storage, openai_api_key, session))
	# Direct submissions and inputs left queued on restart have no new router tool call.
	for input in storage.source_inputs!(id).map_err(Storage.error_message)? {
		wake!(input.session_id)?
	}
	if !storage.route_pending!(id).map_err(Storage.error_message)? {
		return Ok({})
	}
	# Serialize the drainer, not submissions or direct worker wakes.
	Task.exclusive!(
		"router",
		|| match RouterAgent.run!(storage, wake!, RouterAgent.live(openai_api_key)) {
			Ok({}) => {}
			Err(detail) => Stderr.line!("Router: ${detail}")
		},
	)
	Ok({})
}

session_error : Storage.Error -> Core.SessionError
session_error = |error| match error {
	NotFound => UnknownSession
	_ => SessionStorageFailed(Storage.error_message(error))
}
