import pf.Sqlite
import Conversation
import MessageDelivery
import StoredEvent
import Database
import Queries
import Migrations
import MigrationRegistry
import events.SessionEvent
import events.Sync
import http.Feed

Storage := { db : Sqlite.Connection, directory : Str, wake : (() => {}) }.{

	## The notifier must not yield. It runs only after event transactions commit.
	with_wake : Storage, (() => {}) -> Storage
	with_wake = |Storage.{ db, directory, .. }, wake| Storage.{ db, directory, wake }

	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, NotFound, EmptyInstruction, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), TurnNotFound(I64), MigrationFailed(Str)]
	Option(a) : Queries.Option(a)
	SessionInfo : { id : Str, kind : Str, title : Option(Str), auto_title : Str, created_at : Str, updated_at : Str, deleted_at : Option(Str), summary : Str }
	SessionCursor : { activity : I64, id : Str }
	Candidate : { id : Str, title : Str, summary : Str, opening : Option(Str), latest_outcome : Option(Str), active_instruction : Option(Str) }

	close! = |Storage.{ db, .. }| Sqlite.close!(db).map_err(Database.connection_error)

	open! : Str, Migrations.Target => Try(Storage, Error)
	open! = |directory, target| {
		db = Sqlite.open!("${directory}/sessions.sqlite3").map_err(|SqliteError(info)| DatabaseFailed(info))?
		match initialize!(db, target) {
			Ok({}) => Ok(Storage.{ db, directory, wake: || {} })
			Err(error) => {
				_ = Sqlite.close!(db)
				Err(error)
			}
		}
	}

	replay_page! : Storage, I64, U8 => Try(Feed.EventPage, Error)
	replay_page! = |Storage.{ db, .. }, after_id, limit| {
		rows = Database.many!(db, Queries.replay_page({ after_id, page_size: Feed.fetch_size(limit) }))?
		Ok(Feed.event_page(rows, limit))
	}

	replay_batch! : Storage, I64 => Try(Sync.Batch, Str)
	replay_batch! = |storage, after| {
		{ items, has_more } = storage.replay_page!(after, 100).map_err(error_message)?
		var $events = []
		for { event_id, event_key, created_at, version, data } in items {
			event = StoredEvent.decode(event_id, version, data).map_err(error_message)?
			$events = $events.append({ event_id, event_key: Some(event_key), created_at: Some(created_at), version, event })
		}
		Ok({ events: $events, has_more })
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
				page = Database.many!(db, Queries.replay_page({ after_id: $after_id, page_size: 256 }))?
				$more = !page.is_empty()
				for { event_id, created_at, version, data, .. } in page {
					apply_event!(db, event_id, created_at, StoredEvent.decode(event_id, version, data)?)?
					$after_id = event_id
				}
			}
			Ok({})
		},
	)

	ensure_session! = |storage, initial| event_transaction!(
		storage,
		|db| {
			if Database.optional!(db, Queries.session_info({ id: initial.session_id }))? == None {
				_ = append!(db, SessionCreated(initial))?
			}
			Ok({})
		},
	)

	record! : Storage, SessionEvent.Event => Try(I64, Error)
	record! = |storage, event| event_transaction!(storage, |db| append!(db, event))

	record_pair! : Storage, SessionEvent.Event, (I64 -> SessionEvent.Event) => Try(I64, Error)
	record_pair! = |storage, first, second| event_transaction!(storage, |db| append_pair!(db, first, second))

	record_submission! : Storage, Str, MessageDelivery.Request => Try(MessageDelivery.RecordResult, Error)
	record_submission! = |storage, router, submission| event_transaction!(
		storage,
		|db| {
			previous = match submission.client_message_id {
				Some(id) => Database.optional!(db, Queries.event_by_key({ event_key: id }))?
				None => None
			}
			match MessageDelivery.plan(router, submission, previous)? {
				Routed(session, event) => append!(db, event).map_ok(|_| Recorded(session))
				Direct(session, event, instruction) => append_pair!(db, event, instruction).map_ok(|_| Recorded(session))
				Duplicate(session) => Ok(Duplicate(session))
				Conflict => Ok(Conflict)
			}
		},
	)

	turn_input! : Storage, Str, I64 => Try(I64, Error)
	turn_input! = |Storage.{ db, .. }, session, turn| Database.one!(db, Queries.turn_state({ session, turn })).map_ok(|row| row.input_id)

	SessionMessage : { id : I64, item : Conversation.Event }

	open_turn! : Storage, Str => Try({ id : I64, input_id : I64, messages : List(SessionMessage), first_turn_id : I64, auto_title : Str }, Error)
	open_turn! = |storage, session| event_transaction!(
		storage,
		|db| {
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
			first_turn_id = match work.first_turn_id {
				Some(first) => first
				None => id
			}
			Ok({ id, input_id, messages: $messages, first_turn_id, auto_title: work.auto_title })
		},
	)

	TurnChange : [Reply(Conversation.Reply), Result(I64, Str), Succeeded, Failed(Str)]
	append_events! : Storage, Str, I64, List(TurnChange) => Try([Appended(List({ id : I64, event : SessionEvent.Event })), AlreadyClosed], Error)
	append_events! = |storage, session, turn, changes| event_transaction!(
		storage,
		|db| {
			state = turn_state!(db, session, turn)?
			if state.end_id != None {
				return Ok(AlreadyClosed)
			}
			var $parent = state.tail_id
			var $appended = []
			for change in changes {
				event = turn_event(session, turn, state.input_id, $parent, change)
				$parent = append!(db, event)?
				$appended = $appended.append({ id: $parent, event })
			}
			Ok(Appended($appended))
		},
	)

	save_initial_metadata! : Storage, Str, (SessionInfo -> Option({ title : Str, summary : Str })) => Try({}, Error)
	save_initial_metadata! = |storage, session, merge| event_transaction!(
		storage,
		|db| {
			info = match Database.optional!(db, Queries.session_info({ id: session }))? {
				Some(row) if row.deleted_at == None => row
				_ => return Ok({})
			}
			match merge(info) {
				Some({ title, summary }) if title != info.auto_title or summary != info.summary => append!(db, InitialMetadata({ session_id: session, title, summary })).map_ok(|_| {})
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
	rename_session! = |storage, id, title| event_transaction!(
		storage,
		|db| {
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
	delete_session! = |storage, id| event_transaction!(
		storage,
		|db| {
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

	repl_program! : Storage, I64 => Try(Option({ bundle : List(U8) }), Error)
	repl_program! = |Storage.{ db, .. }, call_event_id| Database.optional!(db, Queries.repl_program({ call_event_id: call_event_id }))

	repl_replies! : Storage, I64 => Try(List(Try(Str, Str)), Error)
	repl_replies! = |Storage.{ db, .. }, call_event_id| {
		var $replies = []
		for { step, ok, text } in Database.many!(db, Queries.repl_replies({ call_event_id: call_event_id }))? {
			if step != $replies.len().to_i64_wrap() {
				return Err(DecodeFailed("repl_replies.step"))
			}
			$replies = $replies.append(
				if ok == 1 {
					Ok(text)
				} else {
					Err(text)
				},
			)
		}
		Ok($replies)
	}

	save_repl_program! : Storage, I64, Str, List(U8) => Try({}, Error)
	save_repl_program! = |Storage.{ db, .. }, call_event_id, source, bundle| transaction!(db, || Database.execute!(db, Queries.save_repl_program({ call_event_id, source, bundle })))

	append_repl_reply! : Storage, I64, I64, Try(Str, Str), I64 => Try({}, Error)
	append_repl_reply! = |Storage.{ db, .. }, call_event_id, step, reply, journal_bytes| {
		(ok, text) = match reply {
			Ok(value) => (1, value)
			Err(detail) => (0, detail)
		}
		transaction!(db, || Database.execute!(db, Queries.append_repl_reply({ call_event_id, step, ok, text, journal_bytes })))
	}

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
		EmptyInstruction => "Expected a nonempty instruction"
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

turn_event : Str, I64, I64, I64, Storage.TurnChange -> SessionEvent.Event
turn_event = |session_id, turn_id, input_id, parent_id, change| match change {
	Reply(Assistant(content, phase)) => AssistantMessage({ session_id, turn_id, parent_id, content, phase })
	Reply(Reasoning(content)) => ReasoningReceived({ session_id, turn_id, parent_id, content })
	Reply(ToolCall({ call_id, tool })) => ToolCalled({ session_id, turn_id, parent_id, call_id, tool })
	Result(call_event_id, output) => ToolReturned({ session_id, turn_id, parent_id, call_event_id, output })
	Succeeded => TurnSucceeded({ session_id, turn_id, parent_id, input_id })
	Failed(detail) => TurnFailed({ session_id, turn_id, parent_id, input_id, detail })
}

append_pair! = |db, first, second| {
	id = append!(db, first)?
	append!(db, second(id))
}

append! : Sqlite.Connection, SessionEvent.Event => Try(I64, Storage.Error)
append! = |db, event| {
	match StoredEvent.worker_for(event)? {
		Some(id) => {
			_ = Database.one!(db, Queries.require_live_worker({ id: id }))?
		}
		None => {}
	}
	match event {
		SessionCreated({ session_id, .. }) => {
			if Database.optional!(db, Queries.session_info({ id: session_id }))? != None {
				return Err(NotFound)
			}
		}
		_ => {}
	}
	version = SessionEvent.version
	data = SessionEvent.encode(event)
	query = match StoredEvent.supplied_key(event) {
		Some(event_key) => Queries.append_keyed_event({ event_key, version, data })
		None => Queries.append_event({ version, data })
	}
	{ event_id, created_at } = Database.one!(db, query)?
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
	UserReceived({ session_id, content, .. }) => receive!(db, session_id, event_id, "user", content, None)
	ReportReceived(report) => receive!(db, report.session_id, event_id, "worker", Conversation.report_text(report), None)
	InstructionReceived({ session_id, content, source, .. }) => receive!(db, session_id, event_id, "user", content, Some(source))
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

initialize! : Sqlite.Connection, Migrations.Target => Try({}, Storage.Error)
initialize! = |db, target| {
	applied = Migrations.applied!(db)?
	changes = Migrations.plan(MigrationRegistry.entries, applied, target).map_err(|why| MigrationFailed(why))?
	Sqlite.enable_wal!(db).map_err(Database.connection_error)?
	# We want REPL progress and message history to be durable.
	exec!(db, "PRAGMA synchronous = FULL")?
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

event_transaction! : Storage, (Sqlite.Connection => Try(a, Storage.Error)) => Try(a, Storage.Error)
event_transaction! = |Storage.{ db, wake: wake!, .. }, action!| {
	value = transaction!(db, || action!(db))?
	wake!()
	Ok(value)
}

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
