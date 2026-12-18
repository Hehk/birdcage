import App
import AppRuntime
import Migrations
import Session
import Storage

Core := [].{
	open_storage! : Str => Try(Storage, Str)
	open_storage! = |directory| {
		storage = open_database!(directory, Latest)?
		match storage.ensure_router!() {
			Ok({}) => Ok(storage)
			Err(error) => {
				_ = storage.close!()
				Err(Storage.error_message(error))
			}
		}
	}

	open_database! : Str, Migrations.Target => Try(Storage, Str)
	open_database! = |sessions_directory, target| Session.open_storage!(sessions_directory, target).map_err(
		|error| match error {
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${Str.inspect(io)}"
			LockStorageFailed({ directory, error: AlreadyLocked }) => "Another Birdcage server owns the state directory: ${directory}"
			LockStorageFailed({ directory, error: lock_error }) => "Could not lock state directory ${directory}: ${Str.inspect(lock_error)}"
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	migrate! = |directory, target| {
		storage = open_database!(directory, target)?
		storage.close!().map_err(Storage.error_message)
	}

	rebuild! : Str => Try({}, Str)
	rebuild! = |directory| {
		storage = open_database!(directory, Latest)?
		result = storage.rebuild!()
		closed = storage.close!()
		result.map_err(Storage.error_message)?
		closed.map_err(Storage.error_message)
	}

	Option(a) : Storage.Option(a)
	SessionInfo : Storage.SessionInfo
	SessionCursor : Storage.SessionCursor
	AuditEvent : Storage.AuditEvent
	SessionError : [UnknownSession, ReadOnlySession, SessionStorageFailed(Str)]

	router_session_id : Str
	router_session_id = Storage.router_session_id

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
	rename_session! = |storage, id, title| if id == router_session_id {
		Err(ReadOnlySession)
	} else {
		storage.rename_session!(id, title).map_err(session_error)
	}

	delete_session! : Storage, Str => Try({}, SessionError)
	delete_session! = |storage, id| if id == router_session_id {
		Err(ReadOnlySession)
	} else {
		storage.delete_session!(id).map_err(session_error)
	}

	Submission : App.Submission
	Inbox : AppRuntime.Inbox
	submit! = AppRuntime.submit!
	pending_sessions! = |storage| storage.pending_sessions!().map_err(Storage.error_message)
	run! = AppRuntime.run!
}

session_error : Storage.Error -> Core.SessionError
session_error = |error| match error {
	NotFound => UnknownSession
	_ => SessionStorageFailed(Storage.error_message(error))
}
