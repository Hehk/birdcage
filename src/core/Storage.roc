import pf.Sqlite
import Conversation
import Database
import Queries
import Migrations
import MigrationRegistry
import SessionEvent

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, NotFound, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), TurnNotFound(I64), MigrationFailed(Str)]
	Option(a) : Queries.Option(a)
	SessionInfo : { id : Str, kind : Str, title : Option(Str), auto_title : Str, created_at : Str, updated_at : Str, deleted_at : Option(Str), summary : Str }
	SessionCursor : { activity : I64, id : Str }
	Candidate : { id : Str, title : Str, summary : Str, opening : Option(Str), latest_outcome : Option(Str), active_instruction : Option(Str) }

	close! = |Storage.{ db, .. }| Sqlite.close!(db).map_err(Database.connection_error)

	open! : Str, Migrations.Target => Try(Storage, Error)
	open! = |directory, target| {
		db = Sqlite.open!("${directory}/sessions.sqlite3").map_err(|SqliteError(info)| DatabaseFailed(info))?
		match initialize!(db, target) {
			Ok({}) => Ok(Storage.{ db, directory })
			Err(error) => {
				_ = Sqlite.close!(db)
				Err(error)
			}
		}
	}

	rebuild! : Storage => Try({}, Error)
	rebuild! = |Storage.{ db, .. }| transaction!(
		db,
		|| {
			for command in [
				Queries.clear_work(),
				Queries.clear_messages(),
				Queries.clear_turns(),
				Queries.clear_sessions(),
			] {
				Database.execute!(db, command)?
			}
			var $after_id = 0.I64
			var $more = True
			while $more {
				page = Database.many!(db, Queries.replay_page({ after_id: $after_id }))?
				$more = !page.is_empty()
				for { event_id, created_at, version, data } in page {
					apply_event!(db, event_id, created_at, decode_event(event_id, version, data)?)?
					$after_id = event_id
				}
			}
			Ok({})
		},
	)

	router_session_id : Str
	router_session_id = "router"

	ensure_router! : Storage => Try({}, Error)
	ensure_router! = |Storage.{ db, .. }| transaction!(
		db,
		|| {
			if Database.optional!(db, Queries.session_info({ id: router_session_id }))? == None {
				_ = append!(db, SessionCreated({ session_id: router_session_id, kind: Router, title: Some("Router") }))?
			}
			Ok({})
		},
	)

	Incoming : { id : I64, message : Conversation.Message }

	append_user_message! : Storage, Str => Try(I64, Error)
	append_user_message! = |Storage.{ db, .. }, content| transaction!(db, || append!(db, UserReceived({ session_id: router_session_id, content })))

	append_session_message! : Storage, Str, Str => Try(I64, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			source = append!(db, DirectSubmitted({ session_id: router_session_id, to: session, content: message }))?
			insert_input!(db, session, message, source)
		},
	)

	queue_summary! : Storage, Str, Str => Try(Incoming, Error)
	queue_summary! = |Storage.{ db, .. }, worker_id, summary| transaction!(
		db,
		|| {
			report = { session_id: router_session_id, worker_id, summary }
			id = append!(db, ReportReceived(report))?
			Ok({ id, message: { role: Worker, content: SessionEvent.report_text(report) } })
		},
	)

	pending_sessions! : Storage => Try(List(Str), Error)
	pending_sessions! = |Storage.{ db, .. }| Database.many!(db, Queries.pending_sessions()).map_ok(|rows| rows.map(|row| row.id))

	create_worker! = |Storage.{ db, .. }, turn, session, text| transaction!(
		db,
		|| {
			if Database.optional!(db, Queries.session_info({ id: session }))? != None {
				return Err(NotFound)
			}
			_ = append!(db, SessionCreated({ session_id: session, kind: Worker, title: None }))?
			insert_input!(db, session, text, router_source!(db, turn)?)
		},
	)

	send_input! = |Storage.{ db, .. }, turn, session, text| transaction!(db, || insert_input!(db, session, text, router_source!(db, turn)?))

	SessionMessage : { id : I64, item : Conversation.Event }

	open_turn! : Storage, Str => Try({ id : I64, input_id : I64, messages : List(SessionMessage) }, Error)
	open_turn! = |Storage.{ db, .. }, session| transaction!(
		db,
		|| {
			work = Database.one!(db, Queries.session_work({ session: session }))?
			input_id = match work.pending_input_id {
				Some(id) => id
				None => return Err(InputUnavailable)
			}
			id = match work.open_turn_id {
				Some(turn) => turn
				None => append!(db, TurnStarted({ session_id: session, input_id }))?
			}
			var $messages = []
			for row in Database.many!(db, Queries.history({ session: session }))? {
				$messages = $messages.append({ id: row.event_id, item: conversation_item(row)? })
			}
			Ok({ id, input_id, messages: $messages })
		},
	)

	append_events! : Storage, Str, I64, List(SessionEvent.Change) => Try([Appended(List({ id : I64, event : SessionEvent.Event })), AlreadyClosed], Error)
	append_events! = |Storage.{ db, .. }, session, turn, changes| transaction!(
		db,
		|| {
			state = turn_state!(db, session, turn)?
			if state.end_id != None {
				return Ok(AlreadyClosed)
			}
			var $parent = state.tail_id
			var $appended = []
			for change in changes {
				event = SessionEvent.turn_event(session, turn, state.input_id, $parent, change)
				$parent = append!(db, event)?
				$appended = $appended.append({ id: $parent, event })
			}
			Ok(Appended($appended))
		},
	)

	needs_initial_metadata! : Storage, Str, I64 => Try(Bool, Error)
	needs_initial_metadata! = |Storage.{ db, .. }, session, turn| {
		match Database.optional!(db, Queries.session_info({ id: session }))? {
			Some(info) if info.kind == "worker" and info.auto_title == "" => {
				first = Database.optional!(db, Queries.first_turn({ session: session }))?
				Ok(first == Some({ turn_id: turn }))
			}
			_ => Ok(False)
		}
	}

	save_initial_metadata! : Storage, Str, Str, Str => Try({}, Error)
	save_initial_metadata! = |Storage.{ db, .. }, session, title, summary| transaction!(
		db,
		|| {
			match Database.optional!(db, Queries.session_info({ id: session }))? {
				Some(info) if info.kind == "worker" and info.deleted_at == None => {
					next_title = if info.auto_title == "" {
						title
					} else {
						info.auto_title
					}
					next_summary = if info.summary == "" {
						summary
					} else {
						info.summary
					}
					if next_title != info.auto_title or next_summary != info.summary {
						_ = append!(db, InitialMetadata({ session_id: session, title: next_title, summary: next_summary }))?
					}
					Ok({})
				}
				_ => Ok({})
			}
		},
	)

	list_sessions! : Storage, SessionCursor, I64 => Try(List({ session : SessionInfo, activity : I64 }), Error)
	list_sessions! = |Storage.{ db, .. }, after, page_size| {
		rows = Database.many!(db, Queries.list_sessions({ cursor_id: after.id, activity: after.activity, page_size }))?
		Ok(
			rows.map(
				|{ id, kind, title, auto_title, created_at, updated_at, deleted_at, summary, activity }| {
					session: { id, kind, title, auto_title, created_at, updated_at, deleted_at, summary },
					activity,
				},
			),
		)
	}

	rename_session! : Storage, Str, Option(Str) => Try(SessionInfo, Error)
	rename_session! = |Storage.{ db, .. }, id, title| transaction!(
		db,
		|| {
			info = Database.one!(db, Queries.session_info({ id: id }))?
			if info.kind != "worker" or info.deleted_at != None {
				return Err(NotFound)
			}
			if info.title == title {
				return Ok(info)
			}
			_ = append!(db, SessionRenamed({ session_id: id, title }))?
			Database.one!(db, Queries.session_info({ id: id }))
		},
	)

	delete_session! : Storage, Str => Try({}, Error)
	delete_session! = |Storage.{ db, .. }, id| transaction!(
		db,
		|| {
			info = Database.one!(db, Queries.session_info({ id: id }))?
			if info.kind != "worker" {
				return Err(NotFound)
			}
			if info.deleted_at == None {
				_ = append!(db, SessionDeleted({ session_id: id }))?
			}
			Ok({})
		},
	)

	search_sessions! : Storage, Str => Try(List(Candidate), Error)
	search_sessions! = |Storage.{ db, .. }, query| Database.many!(db, Queries.routing_candidates({ term: query.trim() }))

	Dialogue : { event_id : I64, turn_id : Option(I64), kind : Str, phase : Option(Str), content : Str }
	read_dialogue! : Storage, Str, I64, I64 => Try(List(Dialogue), Error)
	read_dialogue! = |Storage.{ db, .. }, session, from_id, page_size| {
		_ = Database.one!(db, Queries.require_worker({ id: session }))?
		Database.many!(db, Queries.read_dialogue({ session, from_id, page_size }))
	}

	error_message : Error -> Str
	error_message = |error| match error {
		NotFound => "Session not found"
		InputUnavailable => "No pending input"
		UnexpectedRow => "Unexpected SQLite row"
		DecodeFailed(name) => "Unexpected SQLite row for ${name}"
		UnknownEvent(kind) => "Unexpected session event: ${kind}"
		TurnNotFound(id) => "Turn ${id.to_str()} not found"
		MigrationFailed(detail) => detail
		InvalidConnection => "Invalid SQLite connection"
		InvalidStatement => "Invalid SQLite statement"
		DatabaseFailed({ code, detail }) => "SQLite ${Str.inspect(code)}: ${detail}"
	}
}

append! : Sqlite.Connection, SessionEvent.Event => Try(I64, Storage.Error)
append! = |db, event| {
	{ event_id, created_at } = Database.one!(db, Queries.append_event({ version: SessionEvent.version, data: SessionEvent.encode(event) }))?
	apply_event!(db, event_id, created_at, event)?
	Ok(event_id)
}

apply_event! : Sqlite.Connection, I64, Str, SessionEvent.Event => Try({}, Storage.Error)
apply_event! = |db, event_id, stamp, event| match event {
	SessionCreated({ session_id, kind, title }) => {
		name = match kind {
			Router => "router"
			Worker => "worker"
		}
		Database.execute!(db, Queries.create_session({ id: session_id, kind: name, title, stamp }))
	}
	InitialMetadata({ session_id, title, summary }) => Database.one!(db, Queries.save_initial_metadata({ id: session_id, title, summary, stamp })).map_ok(|_| {})
	SessionRenamed({ session_id, title }) => Database.one!(db, Queries.rename_session({ id: session_id, title, stamp })).map_ok(|_| {})
	SessionDeleted({ session_id }) => Database.one!(db, Queries.delete_session({ id: session_id, stamp })).map_ok(|_| {})
	UserReceived({ session_id, content }) => receive!(db, session_id, event_id, "user", content, None)
	ReportReceived(report) => receive!(db, report.session_id, event_id, "worker", SessionEvent.report_text(report), None)
	InstructionReceived({ session_id, content, source }) => receive!(db, session_id, event_id, "user", content, Some(source))
	DirectSubmitted({ session_id, content, .. }) => save!(db, message_row(event_id, session_id, "user", content))
	TurnStarted({ session_id, input_id }) => {
		Database.execute!(db, Queries.record_activity({ event_id, session: session_id }))?
		Database.execute!(db, Queries.start_turn({ turn: event_id, session: session_id, input_id }))?
		Database.execute!(db, Queries.set_open_turn({ session: session_id, turn_id: Some(event_id) }))
	}
	AssistantMessage(p) => {
		row = message_row(event_id, p.session_id, "assistant", p.content)
		advance!(db, p, { ..row, phase: Conversation.phase_name(p.phase) })
	}
	ReasoningReceived(p) => advance!(db, p, message_row(event_id, p.session_id, "reasoning", p.content))
	ToolCalled(p) => {
		Repl({ source }) = p.tool
		row = message_row(event_id, p.session_id, "tool_call", source)
		advance!(db, p, { ..row, call_id: Some(p.call_id) })
	}
	ToolReturned(p) => {
		row = message_row(event_id, p.session_id, "tool_result", p.output)
		advance!(db, p, { ..row, call_event_id: Some(p.call_event_id) })
	}
	TurnSucceeded(p) => finish!(db, p, event_id, "succeeded", "")
	TurnFailed(p) => finish!(db, p, event_id, "failed", p.detail)
}

message_row = |event_id, session, kind, content| {
	event_id,
	session,
	kind,
	content,
	role: None,
	phase: None,
	turn: None,
	source: None,
	call_id: None,
	call_event_id: None,
}

save! = |db, row| {
	Database.execute!(db, Queries.insert_message(row))?
	Database.execute!(db, Queries.record_activity({ event_id: row.event_id, session: row.session }))
}

receive! = |db, session, event_id, role, content, source| {
	row = message_row(event_id, session, "message_received", content)
	save!(db, { ..row, role: Some(role), source })?
	Database.execute!(db, Queries.remember_input({ session, input_id: Some(event_id) }))
}

advance! = |db, { turn_id, parent_id, .. }, row| {
	update = Queries.advance_turn({ event_id: row.event_id, session: row.session, turn: turn_id, parent: parent_id })
	match Database.optional!(db, update)? {
		Some(_) => save!(db, { ..row, turn: Some(turn_id) })
		None => Err(TurnNotFound(turn_id))
	}
}

finish! = |db, payload, event_id, outcome, content| {
	advance!(db, payload, message_row(event_id, payload.session_id, "turn_${outcome}", content))?
	Database.execute!(db, Queries.finish_turn({ turn: payload.turn_id, event_id: Some(event_id), outcome }))?
	Database.execute!(db, Queries.clear_session_work({ session: payload.session_id }))
}

insert_input! = |db, session, content, source| {
	_ = Database.one!(db, Queries.require_live_worker({ id: session }))?
	append!(db, InstructionReceived({ session_id: session, source, content }))
}

router_source! = |db, turn| Database.one!(db, Queries.router_source({ turn: turn })).map_ok(|row| row.input_id)

turn_state! = |db, session, turn| match Database.optional!(db, Queries.turn_state({ session, turn }))? {
	Some(row) => Ok(row)
	None => Err(TurnNotFound(turn))
}

conversation_item = |{ event_id, kind, message_role, phase, content, call_id, call_event_id }| match (kind, message_role, call_id, call_event_id) {
	("message_received", Some("user"), _, _) => Ok(Message({ role: User, content }))
	("message_received", Some("worker"), _, _) => Ok(Message({ role: Worker, content }))
	("user", _, _, _) => Ok(Message({ role: Direct, content }))
	("assistant", _, _, _) => {
		parsed = Conversation.parse_phase(phase).map_err(|InvalidPhase(name)| DecodeFailed(name))?
		Ok(Assistant(content, parsed))
	}
	("reasoning", _, _, _) => Ok(Reasoning(content))
	("tool_call", _, Some(id), _) => Ok(Call(event_id, { call_id: id, tool: Repl({ source: content }) }))
	("tool_result", _, _, Some(id)) => Ok(ToolResult({ call_event_id: id, output: content }))
	("turn_succeeded", _, _, _) => Ok(Finished(Ok({})))
	("turn_failed", _, _, _) => Ok(Finished(Err(content)))
	_ => Err(DecodeFailed("session message ${event_id.to_str()}"))
}

decode_event : I64, I64, Str -> Try(SessionEvent.Event, [DecodeFailed(Str), UnknownEvent(Str)])
decode_event = |id, stored_version, data| SessionEvent.decode(stored_version, data).map_err(
	|error| match error {
		Malformed => DecodeFailed("event ${id.to_str()} payload")
		UnsupportedVersion(version) => UnknownEvent("event ${id.to_str()} version ${version.to_str()}")
	},
)

expect decode_event(262, 2, "not JSON") == Err(UnknownEvent("event 262 version 2"))

initialize! : Sqlite.Connection, Migrations.Target => Try({}, Storage.Error)
initialize! = |db, target| {
	applied = Migrations.applied!(db)?
	changes = Migrations.plan(MigrationRegistry.entries, applied, target).map_err(|why| MigrationFailed(why))?
	Sqlite.enable_wal!(db).map_err(Database.connection_error)?
	# SQLite REPLACE bypasses delete triggers unless recursive triggers are enabled.
	exec!(db, "PRAGMA recursive_triggers = ON")?
	exec!(db, "PRAGMA foreign_keys = ON")?
	for change in changes {
		rebuild = match change.action {
			Rebuild(_) => True
			_ => False
		}
		if rebuild {
			exec!(db, "PRAGMA foreign_keys = OFF")?
		}
		transaction!(db, || Migrations.apply!(db, change)).map_err(|error| MigrationFailed("Migration ${Str.inspect(change.number)} ${change.name} (${Str.inspect(change.direction)}): ${Storage.error_message(error)}"))?
		if rebuild {
			exec!(db, "PRAGMA foreign_keys = ON")?
		}
	}
	Ok({})
}

exec! : Sqlite.Connection, Str => Try({}, Storage.Error)
exec! = |db, sql| Sqlite.exec!(db, sql).map_err(Database.connection_error)

# BEGIN may yield while waiting for a writer lock. Once it succeeds, the body must use only non-yielding SQLite effects.
transaction! : Sqlite.Connection, (() => Try(a, Storage.Error)) => Try(a, Storage.Error)
transaction! = |db, action!| {
	Sqlite.begin_immediate!(db).map_err(Database.connection_error)?
	result = match action!() {
		Ok(value) => exec!(db, "COMMIT").map_ok(|_| value)
		Err(error) => Err(error)
	}
	match result {
		Ok(value) => Ok(value)
		Err(error) => {
			exec!(db, "ROLLBACK")?
			Err(error)
		}
	}
}
