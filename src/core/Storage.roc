import pf.Sqlite
import Conversation
import ToolCodec
import Database
import Queries
import Migrations
import MigrationRegistry
import SessionEvent
import SessionProjection

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, EmptyInstruction, NotFound, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), TurnNotFound(I64), CallNotFound(I64), MigrationFailed(Str)]
	Option(a) : Queries.Option(a)
	SessionInfo : { id : Str, kind : Str, title : Option(Str), auto_title : Str, created_at : Str, updated_at : Str, deleted_at : Option(Str), summary : Str }
	SessionCursor : { activity : I64, id : Str }
	AuditEvent : {
		id : I64,
		kind : Str,
		message_role : Option(Str),
		phase : Option(Str),
		content : Option(Str),
		parent_id : Option(I64),
		turn_id : Option(I64),
		source_event_id : Option(I64),
		tool_call_event_id : Option(I64),
		tool : Option(Str),
		call_id : Option(Str),
		arguments : Option(Str),
		created_at : Str,
	}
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
			SessionProjection.clear!(db)?
			var $after_id = 0.I64
			var $more = True
			while $more {
				page = Database.many!(db, Queries.replay_page({ after_id: $after_id }))?
				$more = !page.is_empty()
				for { event_id, created_at, data } in page {
					SessionProjection.apply!(db, event_id, created_at, decode_event(event_id, data)?)?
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
				_ = append!(db, router_session_id, SessionCreated({ kind: Router, title: Some("Router") }))?
			}
			Ok({})
		},
	)

	Incoming : { id : I64, message : Conversation.Message }

	append_user_message! : Storage, Str => Try(I64, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || append!(db, router_session_id, UserReceived(message)))

	append_session_message! : Storage, Str, Str => Try(I64, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			source = append!(db, router_session_id, DirectSubmitted({ to: session, content: message }))?
			insert_input!(db, session, message, source)
		},
	)

	queue_summary! : Storage, Str, Str => Try(Incoming, Error)
	queue_summary! = |Storage.{ db, .. }, session_id, summary| transaction!(
		db,
		|| {
			if summary.trim().is_empty() {
				return Err(EmptyInstruction)
			}
			report = { session_id, summary }
			id = append!(db, router_session_id, ReportReceived(report))?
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
			_ = append!(db, session, SessionCreated({ kind: Worker, title: None }))?
			insert_input!(db, session, text, router_source!(db, turn)?)
		},
	)

	send_input! = |Storage.{ db, .. }, turn, session, text| transaction!(db, || insert_input!(db, session, text, router_source!(db, turn)?))

	load_turn! : Storage, Str => Try({ id : I64, opening : Incoming, events : List(Conversation.Event) }, Error)
	load_turn! = |Storage.{ db, .. }, session| transaction!(
		db,
		|| {
			work = match Database.optional!(db, Queries.session_work({ session: session }))? {
				Some(row) => row
				None => return Err(InputUnavailable)
			}
			input = match work.pending_input_id {
				Some(id) => id
				None => return Err(InputUnavailable)
			}
			opening = SessionProjection.opening!(db, input)?
			id = match work.open_turn_id {
				Some(turn) => turn
				None => append!(db, session, TurnStarted(input))?
			}
			Ok({ id, opening, events: SessionProjection.history!(db, session, input)? })
		},
	)

	accept_block! : Storage, Str, I64, Conversation.Block => Try(List(I64), Error)
	accept_block! = |Storage.{ db, .. }, session, turn, items| transaction!(
		db,
		|| {
			state = turn_state!(db, session, turn)?
			terminal = Conversation.ends_turn(items)
			if state.end_id != None {
				return if terminal {
					Ok([])
				} else {
					Err(TurnNotFound(turn))
				}
			}
			if SessionProjection.next_call!(db, turn)? != None or Conversation.block(Ok(items)).is_err() {
				return Err(UnexpectedRow)
			}
			var $parent = state.tail_id
			var $queue = []
			for item in items {
				step = match item {
					Assistant(text, phase) => Assistant(text, phase)
					Reasoning(text) => Reasoning(text)
					ToolCall(call) => ToolCalled(call)
				}
				$parent = advance!(db, session, turn, $parent, step)?
				match item {
					ToolCall(_) => {
						$queue = $queue.append($parent)
					}
					_ => {}
				}
			}
			if terminal {
				_ = advance!(db, session, turn, $parent, Succeeded(state.input_id))?
			}
			Ok($queue)
		},
	)

	finish_call! : Storage, Str, I64, Conversation.PendingCall, Str => Try({}, Error)
	finish_call! = |Storage.{ db, .. }, session, turn, pending, output| transaction!(
		db,
		|| {
			state = turn_state!(db, session, turn)?
			if state.end_id != None {
				return Err(TurnNotFound(turn))
			}
			if SessionProjection.next_call!(db, turn)? != Some(pending) {
				return Err(CallNotFound(pending.event_id))
			}
			advance!(db, session, turn, state.tail_id, ToolReturned({ call_event_id: pending.event_id, output })).map_ok(|_| {})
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
						_ = append!(db, session, InitialMetadata({ title: next_title, summary: next_summary }))?
					}
					Ok({})
				}
				_ => Ok({})
			}
		},
	)

	fail_turn! : Storage, Str, I64, Str => Try({}, Error)
	fail_turn! = |Storage.{ db, .. }, session, turn, detail| transaction!(
		db,
		|| {
			state = turn_state!(db, session, turn)?
			if state.end_id != None {
				Ok({})
			} else {
				advance!(db, session, turn, state.tail_id, Failed({ input: state.input_id, detail })).map_ok(|_| {})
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

	session_info! : Storage, Str => Try(SessionInfo, Error)
	session_info! = |Storage.{ db, .. }, id| Database.one!(db, Queries.session_info({ id: id }))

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
			_ = append!(db, id, SessionRenamed(title))?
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
				_ = append!(db, id, SessionDeleted)?
			}
			Ok({})
		},
	)

	session_events! : Storage, Str, I64, I64 => Try(List(AuditEvent), Error)
	session_events! = |Storage.{ db, .. }, session, after_id, page_size| {
		var $events = []
		for { event_id, created_at, data, call_id } in Database.many!(db, Queries.session_events({ session, after_id, page_size }))? {
			{ fact, .. } = decode_event(event_id, data)?
			$events = $events.append(audit(event_id, created_at, fact, call_id)?)
		}
		Ok($events)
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
		EmptyInstruction => "Expected a nonempty instruction"
		NotFound => "Session not found"
		InputUnavailable => "No pending input"
		UnexpectedRow => "Unexpected SQLite row"
		DecodeFailed(name) => "Unexpected SQLite row for ${name}"
		UnknownEvent(kind) => "Unexpected session event: ${kind}"
		TurnNotFound(id) => "Turn ${id.to_str()} not found"
		CallNotFound(id) => "Tool call ${id.to_str()} not found in this turn"
		MigrationFailed(detail) => detail
		InvalidConnection => "Invalid SQLite connection"
		InvalidStatement => "Invalid SQLite statement"
		DatabaseFailed({ code, detail }) => "SQLite ${Str.inspect(code)}: ${detail}"
	}
}

append! : Sqlite.Connection, Str, SessionEvent.Fact => Try(I64, Storage.Error)
append! = |db, session, fact| {
	record = { session, fact }
	{ event_id, created_at } = Database.one!(db, Queries.append_event({ data: SessionEvent.encode(record) }))?
	SessionProjection.apply!(db, event_id, created_at, record)?
	Ok(event_id)
}

advance! = |db, session, turn, parent, step| append!(db, session, TurnAdvanced({ turn, parent, step }))

insert_input! = |db, session, content, source| {
	if content.trim().is_empty() {
		return Err(EmptyInstruction)
	}
	_ = Database.one!(db, Queries.require_live_worker({ id: session }))?
	append!(db, session, InstructionReceived({ source, content }))
}

router_source! = |db, turn| Database.one!(db, Queries.router_source({ turn: turn })).map_ok(|row| row.input_id)

turn_state! = |db, session, turn| match Database.optional!(db, Queries.turn_state({ session, turn }))? {
	Some(row) => Ok(row)
	None => Err(TurnNotFound(turn))
}

decode_event : I64, Str -> Try(SessionEvent.Record, [DecodeFailed(Str), UnknownEvent(Str)])
decode_event = |id, data| SessionEvent.decode(data).map_err(
	|error| match error {
		Malformed => DecodeFailed("event ${id.to_str()} payload")
		UnsupportedVersion(version) => UnknownEvent("event ${id.to_str()} version ${version.to_str()}")
	},
)

audit : I64, Str, SessionEvent.Fact, Storage.Option(Str) -> Try(Storage.AuditEvent, Storage.Error)
audit = |id, created_at, fact, call_id| {
	base : Storage.AuditEvent
	base = { id, created_at, kind: "", message_role: None, phase: None, content: None, parent_id: None, turn_id: None, source_event_id: None, tool_call_event_id: None, tool: None, call_id: None, arguments: None }
	receive = |role, content, source| { ..base, kind: "message_received", message_role: Some(role), content: Some(content), source_event_id: source }
	match fact {
		UserReceived(content) => Ok(receive("user", content, None))
		ReportReceived(report) => Ok(receive("worker", SessionEvent.report_text(report), None))
		InstructionReceived({ source, content }) => Ok(receive("user", content, Some(source)))
		DirectSubmitted({ content, .. }) => Ok({ ..base, kind: "user", content: Some(content) })
		TurnStarted(input) => Ok({ ..base, kind: "turn_started", source_event_id: Some(input) })
		TurnAdvanced({ turn, parent, step }) => {
			event = { ..base, parent_id: Some(parent), turn_id: Some(turn) }
			match step {
				Assistant(content, phase) => Ok({ ..event, kind: "assistant", content: Some(content), phase: Conversation.phase_name(phase) })
				Reasoning(content) => Ok({ ..event, kind: "reasoning", content: Some(content) })
				ToolCalled(call) => Ok({ ..event, kind: "tool_call", tool: Some(ToolCodec.name(call.tool)), call_id: Some(call.call_id), arguments: Some(ToolCodec.arguments(call.tool)) })
				ToolReturned({ call_event_id, output }) => match call_id {
					None => Err(CallNotFound(call_event_id))
					Some(_) => Ok({ ..event, kind: "tool_result", tool: Some("repl"), call_id, content: Some(output), tool_call_event_id: Some(call_event_id) })
				}
				Succeeded(input) => Ok({ ..event, kind: "turn_succeeded", source_event_id: Some(input) })
				Failed({ input, detail }) => Ok({ ..event, kind: "turn_failed", source_event_id: Some(input), content: Some(detail) })
			}
		}
		_ => Err(UnknownEvent("metadata in session audit"))
	}
}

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
