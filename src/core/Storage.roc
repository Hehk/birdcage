import pf.Sqlite
import Conversation
import ToolCodec
import Database
import Queries
import Migrations
import MigrationRegistry

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, EmptyInstruction, NotFound, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), MissingEventField(I64, Str), TurnNotFound(I64), CallNotFound(I64), MigrationFailed(Str)]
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

	router_session_id : Str
	router_session_id = "router"

	ensure_router! : Storage => Try({}, Error)
	ensure_router! = |Storage.{ db, .. }| Database.optional!(db, Queries.create_session({ id: router_session_id })).map_ok(|_| {})

	Incoming : { id : I64, message : Conversation.Message }

	append_user_message! : Storage, Str => Try(I64, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || receive!(db, router_session_id, User, message, None))

	append_session_message! : Storage, Str, Str => Try(I64, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			{ event_id } = Database.one!(db, Queries.record_direct_message({ content: Some(message) }))?
			insert_input!(db, session, message, event_id)
		},
	)

	queue_summary! : Storage, Str, Str => Try(Incoming, Error)
	queue_summary! = |Storage.{ db, .. }, session_id, summary| {
		if summary.trim().is_empty() {
			return Err(EmptyInstruction)
		}
		content = Json.to_str({ session_id, summary })
		id = receive!(db, router_session_id, Worker, content, None)?
		Ok({ id, message: { role: Worker, content } })
	}

	pending_sessions! : Storage => Try(List(Str), Error)
	pending_sessions! = |Storage.{ db, .. }| {
		rows = Database.many!(db, Queries.pending_sessions())?
		Ok(rows.map(|row| row.session_id))
	}

	create_worker! = |Storage.{ db, .. }, turn, session, text| transaction!(
		db,
		|| {
			_ = Database.one!(db, Queries.create_session({ id: session }))?
			insert_input!(db, session, text, router_source!(db, turn)?)
		},
	)

	send_input! = |Storage.{ db, .. }, turn, session, text| transaction!(db, || insert_input!(db, session, text, router_source!(db, turn)?))

	load_turn! : Storage, Str => Try({ id : I64, opening : Incoming, events : List(Conversation.Event) }, Error)
	load_turn! = |Storage.{ db, .. }, session| {
		pending = match Database.optional!(db, Queries.pending_turn({ session: session }))? {
			None => return Err(InputUnavailable)
			Some(row) => row
		}
		opening = incoming(pending.input_id, pending.message_role, pending.content)?
		id = match pending.turn_id {
			Some(turn) => turn
			None => Database.one!(db, Queries.start_turn({ session: session }))?.event_id
		}
		rows = Database.many!(db, Queries.conversation_events({ session, opening: opening.id }))?
		var $events = []
		for row in rows {
			$events = $events.append(turn_event(row)?)
		}
		Ok({ id, opening, events: $events })
	}

	accept_block! : Storage, Str, I64, Conversation.Block => Try(List(I64), Error)
	accept_block! = |Storage.{ db, .. }, session, turn, items| transaction!(
		db,
		|| {
			terminal = Conversation.ends_turn(items)
			if terminal and finished!(db, turn)? {
				return Ok([])
			}
			var $queue = []
			for item in items {
				match item {
					Assistant(text, phase) => append_text!(db, session, turn, "assistant", text, Conversation.phase_name(phase))?
					Reasoning(reasoning) => append_text!(db, session, turn, "reasoning", reasoning, None)?
					ToolCall(call) => {
						parent = turn_tail!(db, turn)?
						query = Queries.insert_call({
							session,
							tool: Some(ToolCodec.name(call.tool)),
							call_id: Some(call.call_id),
							arguments: Some(ToolCodec.arguments(call.tool)),
							turn: Some(turn),
							parent: Some(parent),
						})
						{ event_id } = Database.one!(db, query)?
						$queue = $queue.append(event_id)
					}
				}
			}
			if terminal {
				finish_turn!(db, session, turn, "turn_succeeded", None)?
			}
			Ok($queue)
		},
	)

	finish_call! : Storage, Str, I64, Conversation.PendingCall, Str => Try({}, Error)
	finish_call! = |Storage.{ db, .. }, session, turn, { event_id, call }, output| transaction!(
		db,
		|| {
			parent = turn_tail!(db, turn)?
			query = Queries.finish_call({
				output: Some(output),
				parent: Some(parent),
				event: event_id,
				session,
				turn: Some(turn),
				tool: Some(ToolCodec.name(call.tool)),
				call_id: Some(call.call_id),
			})
			match Database.optional!(db, query)? {
				Some(_) => Ok({})
				None => Err(CallNotFound(event_id))
			}
		},
	)

	needs_initial_metadata! : Storage, Str, I64 => Try(Bool, Error)
	needs_initial_metadata! = |Storage.{ db, .. }, session, turn| {
		row = Database.optional!(db, Queries.needs_initial_metadata({ session, turn }))?
		Ok(row != None)
	}

	save_initial_metadata! : Storage, Str, Str, Str => Try({}, Error)
	save_initial_metadata! = |Storage.{ db, .. }, session, title, summary| transaction!(db, || Database.execute!(db, Queries.save_initial_metadata({ session, title, summary })))

	fail_turn! : Storage, Str, I64, Str => Try({}, Error)
	fail_turn! = |Storage.{ db, .. }, session, turn, detail| transaction!(
		db,
		|| if finished!(db, turn)? {
			Ok({})
		} else {
			finish_turn!(db, session, turn, "turn_failed", Some(detail))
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
			_ = Database.one!(db, Queries.require_live_worker({ id: id }))?
			Database.execute!(db, Queries.rename_session({ id, title }))?
			Database.one!(db, Queries.session_info({ id: id }))
		},
	)

	delete_session! : Storage, Str => Try({}, Error)
	delete_session! = |Storage.{ db, .. }, id| transaction!(
		db,
		|| {
			_ = Database.one!(db, Queries.require_worker({ id: id }))?
			Database.execute!(db, Queries.delete_session({ id: id }))
		},
	)

	session_events! : Storage, Str, I64, I64 => Try(List(AuditEvent), Error)
	session_events! = |Storage.{ db, .. }, session, after_id, page_size| Database.many!(db, Queries.session_events({ session, after_id, page_size }))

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
		UnknownEvent(kind) => "Unexpected turn event: ${kind}"
		MissingEventField(id, field) => "Event ${id.to_str()} is missing ${field}"
		TurnNotFound(id) => "Turn ${id.to_str()} not found"
		CallNotFound(id) => "Tool call ${id.to_str()} not found in this turn"
		MigrationFailed(detail) => detail
		InvalidConnection => "Invalid SQLite connection"
		InvalidStatement => "Invalid SQLite statement"
		DatabaseFailed({ code, detail }) => "SQLite ${Str.inspect(code)}: ${detail}"
	}
}

required = |value, id, field| match value {
	Some(x) => Ok(x)
	None => Err(MissingEventField(id, field))
}

router_source! = |db, turn| Database.one!(db, Queries.router_source({ turn: turn })).map_ok(|row| row.input_id)

turn_event = |{ event_id, kind, message_role, phase, content, tool, call_id, arguments, tool_call_event_id }| match kind {
	"message_received" => Ok(Message(incoming(event_id, message_role, content)?.message))
	"user" => Ok(Message({ role: Direct, content: required(content, event_id, "content")? }))
	"assistant" => {
		parsed = Conversation.parse_phase(phase).map_err(|InvalidPhase(name)| DecodeFailed("event ${event_id.to_str()} phase: ${name}"))?
		Ok(Assistant(required(content, event_id, "content")?, parsed))
	}
	"turn_succeeded" => Ok(Finished(Ok({})))
	"turn_failed" => Ok(Finished(Err(required(content, event_id, "content")?)))
	"reasoning" => Ok(Reasoning(required(content, event_id, "content")?))
	"tool_call" => {
		call = ToolCodec.decode(
			required(call_id, event_id, "call_id")?,
			required(tool, event_id, "tool")?,
			required(arguments, event_id, "arguments")?,
		).map_err(|_| DecodeFailed("event ${event_id.to_str()} tool call"))?
		Ok(Call(event_id, call))
	}
	"tool_result" => Ok(
		ToolResult({
			call_event_id: required(tool_call_event_id, event_id, "tool_call_event_id")?,
			output: required(content, event_id, "content")?,
		}),
	)
	_ => Err(UnknownEvent(kind))
}

expect {
	row = { event_id: 5.I64, kind: "tool_call", message_role: None, phase: None, content: None, tool: Some("repl"), call_id: Some("a"), arguments: Some("{\"source\":\"123\"}"), tool_call_event_id: None }
	turn_event(row) == Ok(Call(5, { call_id: "a", tool: Repl({ source: "123" }) })) and turn_event({ ..row, tool: Some("other") }).is_err() and
		turn_event({ ..row, arguments: Some("{}") }).is_err() and turn_event({ ..row, call_id: Some(" ") }).is_err()
}

expect {
	incoming(4.I64, Some("developer"), Some("not an instruction")).is_err()
}

expect {
	result = { event_id: 9.I64, kind: "tool_result", message_role: None, phase: None, content: Some(""), tool: None, call_id: None, arguments: None, tool_call_event_id: Some(7.I64) }
	turn_event(result) == Ok(ToolResult({ call_event_id: 7, output: "" })) and
		turn_event({ ..result, content: None }) == Err(MissingEventField(9, "content")) and
			turn_event({ ..result, tool_call_event_id: None }) == Err(MissingEventField(9, "tool_call_event_id"))
}

expect {
	row = { event_id: 7.I64, kind: "assistant", message_role: None, phase: Some("final_answer"), content: Some("done"), tool: None, call_id: None, arguments: None, tool_call_event_id: None }
	end = { ..row, event_id: 8, kind: "turn_succeeded", phase: None, content: None }
	turn_event(row) == Ok(Assistant("done", FinalAnswer)) and turn_event(end) == Ok(Finished(Ok({}))) and
		turn_event({ ..row, phase: Some("draft") }) == Err(DecodeFailed("event 7 phase: draft"))
}

expect {
	row = { event_id: 7.I64, kind: "reasoning", message_role: None, phase: None, content: Some("opaque"), tool: None, call_id: None, arguments: None, tool_call_event_id: None }
	turn_event(row) == Ok(Reasoning("opaque")) and turn_event({ ..row, content: None }) == Err(MissingEventField(7, "content"))
}

incoming : I64, Storage.Option(Str), Storage.Option(Str) -> Try(Storage.Incoming, Storage.Error)
incoming = |id, name, content| {
	role = match required(name, id, "message role")? {
		"user" => User
		"worker" => Worker
		other => return Err(DecodeFailed("event ${id.to_str()} message role: ${other}"))
	}
	Ok({ id, message: { role, content: required(content, id, "content")? } })
}

receive! = |db, session, role, content, source| Database.one!(db, Queries.insert_input({ session, role: Some(Conversation.role_name(role)), content: Some(content), source })).map_ok(|row| row.event_id)

insert_input! : Sqlite.Connection, Str, Str, I64 => Try(I64, Storage.Error)
insert_input! = |db, session, text, source| {
	if text.trim().is_empty() {
		return Err(EmptyInstruction)
	}
	_ = Database.one!(db, Queries.require_live_worker({ id: session }))?
	receive!(db, session, User, text, Some(source))
}

turn_tail! = |db, turn| match Database.optional!(db, Queries.turn_tail({ turn: turn }))? {
	Some({ event_id }) => Ok(event_id)
	None => Err(TurnNotFound(turn))
}

append_text! = |db, session, turn, kind, content, phase| {
	parent = turn_tail!(db, turn)?
	Database.execute!(db, Queries.append_text({ session, kind, phase, content: Some(content), turn: Some(turn), parent: Some(parent) }))
}

finished! = |db, turn| Ok(Database.optional!(db, Queries.finished_turn({ turn: Some(turn) }))? != None)

finish_turn! = |db, session, turn, kind, content| {
	parent = turn_tail!(db, turn)?
	_ = Database.one!(db, Queries.finish_turn({ session, turn, kind, content, parent: Some(parent) }))?
	Ok({})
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
