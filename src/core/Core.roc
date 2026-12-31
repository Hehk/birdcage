import App
import AppRuntime
import MessageDelivery
import Migrations
import Session
import Storage
import http.Feed

Core := [].{
	open_storage! : Str => Try(Storage, Str)
	open_storage! = |directory| {
		storage = open_database!(directory, Latest)?
		match storage.ensure_session!({ session_id: router_session_id, kind: Router, title: Some("Router") }) {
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
		storage = open_database!(directory, RequireLatest)?
		result = storage.rebuild!()
		closed = storage.close!()
		result.map_err(Storage.error_message)?
		closed.map_err(Storage.error_message)
	}

	EventPage : Feed.EventPage
	list_events! : Storage, I64, U8 => Try(EventPage, Str)
	list_events! = |storage, after, limit| {
		rows = storage.replay_page!(after, Feed.fetch_size(limit)).map_err(Storage.error_message)?
		Ok(Feed.event_page(rows, limit))
	}

	Option(a) : Storage.Option(a)
	SessionInfo : Storage.SessionInfo
	SessionCursor : Storage.SessionCursor
	SessionError : [UnknownSession, ReadOnlySession, SessionStorageFailed(Str), ApplicationStopped]

	router_session_id : Str
	router_session_id = App.router_session_id

	list_sessions! : Storage, SessionCursor, U64 => Try(List({ session : SessionInfo, activity : I64 }), SessionError)
	list_sessions! = |storage, after, limit| {
		page_size = limit.to_i64_try().map_err(|_| SessionStorageFailed("Invalid session limit"))?
		storage.list_sessions!(after, page_size).map_err(session_error)
	}

	rename_session! : Storage, Str, Option(Str) => Try(SessionInfo, SessionError)
	rename_session! = |storage, id, title| if id == router_session_id {
		Err(ReadOnlySession)
	} else {
		storage.rename_session!(id, title).map_err(session_error)
	}

	delete_session! : Inbox, Str => Try({}, SessionError)
	delete_session! = |inbox, id| if id == router_session_id {
		Err(ReadOnlySession)
	} else {
		result = AppRuntime.delete_session!(inbox, id).map_err(|Closed| ApplicationStopped)?
		result.map_err(session_error)
	}

	Submission : MessageDelivery.Request
	SubmissionResult : AppRuntime.SubmissionResult
	Inbox : AppRuntime.Inbox
	submit! = AppRuntime.submit!
	with_wake : Storage, Inbox -> Storage
	with_wake = |storage, inbox| Storage.with_wake(storage, || inbox.notify!())

	boot! = AppRuntime.boot!
	close_storage! = Storage.close!
	run! = AppRuntime.run!
}

session_error : Storage.Error -> Core.SessionError
session_error = |error| match error {
	NotFound => UnknownSession
	_ => SessionStorageFailed(Storage.error_message(error))
}
