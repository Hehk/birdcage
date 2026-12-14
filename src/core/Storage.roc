import pf.Sqlite
import Database
import Queries
import Migrations
import MigrationRegistry

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, EmptyInstruction, NotFound, SourceNotFound, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), MissingEventField(I64, Str), TurnNotFound(I64), CallNotFound(I64), MigrationFailed(Str)]
	Message : { role : Str, content : Str }
	Option(a) : Queries.Option(a)
	SessionInfo : { id : Str, kind : Str, title : Option(Str), auto_title : Str, created_at : Str, updated_at : Str, deleted_at : Option(Str), summary : Str }
	SessionCursor : { activity : I64, id : Str }
	AuditEvent : {
		id : I64,
		kind : Str,
		content : Option(Str),
		parent_id : Option(I64),
		turn_id : Option(I64),
		source_chat_event_id : Option(I64),
		worker_outcome_event_id : Option(I64),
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

	RouterEvent : [ModelResponse(Str), ToolResult(Str), Inbox(Str)]
	router_log! : Storage, I64 => Try(List(RouterEvent), Error)
	router_log! = |Storage.{ db, .. }, source| {
		rows = Database.many!(db, Queries.router_log({ source: Some(source) }))?
		var $events = []
		for { router_turn_kind, content } in rows {
			event = match router_turn_kind {
				Some("model_response") => ModelResponse(content)
				Some("tool_result") => ToolResult(content)
				Some("inbox") => Inbox(content)
				Some(kind) => return Err(UnknownEvent(kind))
				None => return Err(DecodeFailed("router_log.router_turn_kind"))
			}
			$events = $events.append(event)
		}
		Ok($events)
	}

	consume_router_messages! : Storage, I64 => Try(List(Message), Error)
	consume_router_messages! = |Storage.{ db, .. }, source| transaction!(
		db,
		|| {
			# Sources with their own log are interrupted routes, not new messages.
			pending = Database.many!(db, Queries.router_inbox({ source, page_size: -1 }))?
			messages = pending.map(|{ role, content, .. }| { role, content })
			if !pending.is_empty() {
				for entry in pending {
					Database.execute!(db, Queries.attach_router_message({ source: Some(source), message_id: entry.id }))?
				}
				# A message may arrive during a tool call. Replay it where it was consumed, after the result.
				append_router_event!(db, source, "inbox", Json.to_str(messages))?
			}
			Ok(messages)
		},
	)

	accept_router_block! : Storage, I64, Str, List(CallId) => Try(BlockResult, Error)
	accept_router_block! = |Storage.{ db, .. }, source, response, ids| transaction!(
		db,
		|| {
			if router_has_messages!(db, source)? {
				Ok(Superseded)
			} else {
				append_router_event!(db, source, "model_response", response)?
				Ok(Accepted(ids))
			}
		},
	)

	finish_router_call! : Storage, I64, Str, Str => Try({}, Error)
	finish_router_call! = |Storage.{ db, .. }, source, call_id, output| append_router_event!(db, source, "tool_result", Json.to_str({ call_id, output }))

	QueuedInput : { session_id : Str, event_id : I64 }
	ClaimedInput : { turn_id : I64, text : Str }

	append_user_message! : Storage, Str => Try(I64, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || Database.one!(db, Queries.insert_user_message({ message: message })).map_ok(|row| row.id))

	append_session_message! : Storage, Str, Str => Try(I64, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			{ id } = Database.one!(db, Queries.insert_direct_message({ message: message }))?
			_ = insert_input!(db, session, message, id)?
			Ok(id)
		},
	)

	queue_summary! : Storage, Str, Str => Try(I64, Error)
	queue_summary! = |Storage.{ db, .. }, session_id, summary| {
		if summary.trim().is_empty() {
			return Err(EmptyInstruction)
		}
		Database.one!(db, Queries.queue_summary({ content: Json.to_str({ session_id, summary }) })).map_ok(|row| row.id)
	}

	recoverable_sources! : Storage => Try(List(I64), Error)
	recoverable_sources! = |Storage.{ db, .. }| {
		rows = Database.many!(db, Queries.recoverable_sources())?
		Ok(rows.map(|row| row.id))
	}

	interrupted_turns! : Storage => Try(List({ session_id : Str, turn_id : I64 }), Error)
	interrupted_turns! = |Storage.{ db, .. }| Database.many!(db, Queries.interrupted_turns())

	route_pending! : Storage, I64 => Try(Bool, Error)
	route_pending! = |Storage.{ db, .. }, source| {
		status = Database.optional!(db, Queries.route_status({ source: source }))?
		Ok(status == Some({ routed: 0 }))
	}

	next_route! : Storage => Try(Option({ id : I64, role : Str, content : Str }), Error)
	next_route! = |Storage.{ db, .. }| Database.optional!(db, Queries.next_route())

	source_inputs! : Storage, I64 => Try(List({ session_id : Str }), Error)
	source_inputs! = |Storage.{ db, .. }, source| Database.many!(db, Queries.source_inputs({ source: Some(source) }))

	create_worker! = |Storage.{ db, .. }, source, session, text| transaction!(
		db,
		|| {
			Database.execute!(db, Queries.create_session({ id: session }))?
			insert_input!(db, session, text, source)
		},
	)

	send_input! = |Storage.{ db, .. }, source, session, text| transaction!(db, || insert_input!(db, session, text, source))

	try_finish_route! : Storage, I64, Str => Try(Bool, Error)
	try_finish_route! = |Storage.{ db, .. }, source, reply| transaction!(
		db,
		|| {
			if router_has_messages!(db, source)? {
				Ok(False)
			} else {
				finish_route!(db, source, reply)?
				Ok(True)
			}
		},
	)

	fail_route! = |Storage.{ db, .. }, source, detail| transaction!(db, || finish_route!(db, source, detail))

	next_runnable_input! : Storage, Str => Try(Option(QueuedInput), Error)
	next_runnable_input! = |Storage.{ db, .. }, session| Database.optional!(db, Queries.next_runnable_input({ session: session }))

	claim_input! : Storage, QueuedInput => Try(ClaimedInput, Error)
	claim_input! = |Storage.{ db, .. }, { session_id, event_id }| transaction!(
		db,
		|| {
			match Database.optional!(db, Queries.claim_input({ input: event_id, session: session_id }))? {
				None => Err(InputUnavailable)
				Some({ event_id: turn_id }) => {
					text = attach_input!(db, event_id, turn_id, turn_id)?
					Ok({ turn_id, text })
				}
			}
		},
	)

	opening_for_turn! : Storage, Str, I64 => Try(Str, Error)
	opening_for_turn! = |Storage.{ db, .. }, session, turn| {
		row = Database.one!(db, Queries.opening_for_turn({ session, turn: Some(turn) }))?
		required(row.content, turn, "opening message")
	}

	ToolCall : { name : Str, call_id : Str, arguments : Str }
	CallId : [WorkerCall(I64), RouterCall(Str)]
	PendingCall : { name : Str, call_id : Str, arguments : Str, event_id : CallId }
	BlockItem : [Assistant(Str), Answer(Str), Reasoning(Str), Call(ToolCall)]
	TurnEvent : [Message(Str), Assistant(Str), Answer(Str), Reasoning(Str), Call(CallId, ToolCall), ToolResult({ call_event_id : CallId, output : Str }), Finished(Str)]

	turn_events! : Storage, I64 => Try(List(TurnEvent), Error)
	turn_events! = |Storage.{ db, .. }, turn| {
		rows = Database.many!(db, Queries.turn_events({ turn: Some(turn) }))?
		var $events = []
		for row in rows {
			$events = $events.append(turn_event(row)?)
		}
		Ok($events)
	}

	# Accepting a response and receiving a message compete for the same SQLite writer.
	BlockResult : [Accepted(List(CallId)), Superseded]
	accept_block! : Storage, Str, I64, List(BlockItem) => Try(BlockResult, Error)
	accept_block! = |Storage.{ db, .. }, session, turn, items| transaction!(
		db,
		|| {
			if has_pending!(db, session, turn)? {
				return Ok(Superseded)
			}
			var $queue = []
			for item in items {
				match item {
					Assistant(text) => append_text!(db, session, turn, "assistant", text)?
					Answer(text) => append_text!(db, session, turn, "answer", text)?
					Reasoning(text) => append_text!(db, session, turn, "reasoning", text)?
					Call(call) => {
						parent = turn_tail!(db, turn)?
						query = Queries.insert_call({
							session,
							tool: Some(call.name),
							call_id: Some(call.call_id),
							arguments: Some(call.arguments),
							turn: Some(turn),
							parent: Some(parent),
						})
						{ event_id } = Database.one!(db, query)?
						$queue = $queue.append(WorkerCall(event_id))
					}
				}
			}
			Ok(Accepted($queue))
		},
	)

	finish_call! : Storage, Str, I64, PendingCall, Str => Try({}, Error)
	finish_call! = |Storage.{ db, .. }, session, turn, call, output| transaction!(
		db,
		|| {
			parent = turn_tail!(db, turn)?
			event = match call.event_id {
				WorkerCall(id) => id
				RouterCall(_) => return Err(UnexpectedRow)
			}
			query = Queries.finish_call({
				output: Some(output),
				parent: Some(parent),
				event,
				session,
				turn: Some(turn),
				tool: Some(call.name),
				call_id: Some(call.call_id),
			})
			match Database.optional!(db, query)? {
				Some(_) => Ok({})
				None => Err(CallNotFound(event))
			}
		},
	)

	consume_messages! : Storage, Str, I64 => Try(List(Str), Error)
	consume_messages! = |Storage.{ db, .. }, session, turn| {
		if !has_pending!(db, session, turn)? {
			return Ok([])
		}
		transaction!(
			db,
			|| {
				rows = Database.many!(db, Queries.pending_messages({ session, turn: Some(turn) }))?
				var $parent = turn_tail!(db, turn)?
				var $texts = []
				for { event_id } in rows {
					text = attach_input!(db, event_id, $parent, turn)?
					$parent = event_id
					$texts = $texts.append(text)
				}
				Ok($texts)
			},
		)
	}

	needs_initial_metadata! : Storage, Str, I64 => Try(Bool, Error)
	needs_initial_metadata! = |Storage.{ db, .. }, session, turn| {
		row = Database.optional!(db, Queries.needs_initial_metadata({ session, turn }))?
		Ok(row != None)
	}

	save_initial_metadata! : Storage, Str, Str, Str => Try({}, Error)
	save_initial_metadata! = |Storage.{ db, .. }, session, title, summary| transaction!(db, || Database.execute!(db, Queries.save_initial_metadata({ session, title, summary })))

	try_finish_turn! : Storage, Str, I64, Str => Try(Bool, Error)
	try_finish_turn! = |Storage.{ db, .. }, session, turn, answer| transaction!(
		db,
		|| {
			if has_pending!(db, session, turn)? {
				return Ok(False)
			}
			if !answer.is_empty() {
				append_text!(db, session, turn, "assistant", answer)?
			}
			finish_worker_turn!(db, turn, answer)?
			Ok(True)
		},
	)

	fail_worker_turn! = |Storage.{ db, .. }, turn, detail| transaction!(db, || finish_worker_turn!(db, turn, detail))

	prior_messages! : Storage, Str, I64 => Try(List(Message), Error)
	prior_messages! = |Storage.{ db, .. }, session, turn| {
		_ = Database.one!(db, Queries.require_session({ id: session }))?
		rows = Database.many!(db, Queries.prior_messages({ session, turn }))?
		var $messages = []
		for row in rows {
			role = if row.kind == "assistant" {
				"assistant"
			} else {
				"user"
			}
			content = required(row.content, row.event_id, "content")?
			$messages = $messages.append({ role, content })
		}
		Ok($messages)
	}

	router_session : SessionInfo
	router_session = { id: "router", kind: "router", title: Some("Router"), auto_title: "", created_at: "", updated_at: "", deleted_at: None, summary: "" }

	list_sessions! : Storage, SessionCursor, I64 => Try(List({ session : SessionInfo, activity : I64 }), Error)
	list_sessions! = |Storage.{ db, .. }, after, page_size| {
		rows = Database.many!(db, Queries.list_sessions({ cursor_id: after.id, activity: after.activity, page_size }))?
		Ok(rows.map(|row| { session: worker_session(row), activity: row.activity }))
	}

	session_info! : Storage, Str => Try(SessionInfo, Error)
	session_info! = |Storage.{ db, .. }, id| if id == router_session.id {
		Ok(router_session)
	} else {
		Database.one!(db, Queries.session_info({ id: id })).map_ok(worker_session)
	}

	rename_session! : Storage, Str, Option(Str) => Try(SessionInfo, Error)
	rename_session! = |Storage.{ db, .. }, id, title| transaction!(db, || Database.one!(db, Queries.rename_session({ id, title })).map_ok(worker_session))

	delete_session! : Storage, Str => Try({}, Error)
	delete_session! = |Storage.{ db, .. }, id| transaction!(
		db,
		|| {
			_ = Database.one!(db, Queries.require_session({ id: id }))?
			Database.execute!(db, Queries.delete_session({ id: id }))
		},
	)

	session_events! : Storage, Str, I64, I64 => Try(List(AuditEvent), Error)
	session_events! = |Storage.{ db, .. }, id, after_id, page_size| {
		if id == router_session.id {
			rows = Database.many!(db, Queries.router_events({ after_id, page_size }))?
			Ok(rows.map(router_audit_event))
		} else {
			rows = Database.many!(db, Queries.worker_events({ session: id, after_id, page_size }))?
			Ok(rows.map(worker_audit_event))
		}
	}

	recent_chat! : Storage, I64 => Try(List(Message), Error)
	recent_chat! = |Storage.{ db, .. }, before_id| Database.many!(db, Queries.recent_chat({ before_id: before_id }))

	search_sessions! : Storage, Str => Try(List(Candidate), Error)
	search_sessions! = |Storage.{ db, .. }, query| Database.many!(db, Queries.routing_candidates({ term: query.trim() }))

	Dialogue : { turn_id : I64, kind : Str, content : Str }
	read_turns! : Storage, Str, U32, U32 => Try(List(Dialogue), Error)
	read_turns! = |Storage.{ db, .. }, session, offset, count| {
		_ = Database.one!(db, Queries.require_session({ id: session }))?
		Database.many!(db, Queries.read_turns({ session, turn_count: count.to_i64(), turn_offset: offset.to_i64() }))
	}

	error_message : Error -> Str
	error_message = |error| match error {
		EmptyInstruction => "Expected a nonempty instruction"
		NotFound => "Session not found"
		SourceNotFound => "Source chat message not found"
		InputUnavailable => "Worker input is missing or already consumed"
		UnexpectedRow => "Unexpected SQLite row"
		DecodeFailed(name) => "Unexpected SQLite row for ${name}"
		UnknownEvent(kind) => "Unexpected turn event: ${kind}"
		MissingEventField(id, field) => "Worker event ${id.to_str()} is missing ${field}"
		TurnNotFound(id) => "Worker turn ${id.to_str()} not found"
		CallNotFound(id) => "Worker tool call ${id.to_str()} not found in this turn"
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

router_has_messages! = |db, source| {
	rows = Database.many!(db, Queries.router_inbox({ source, page_size: 1 }))?
	Ok(!rows.is_empty())
}

append_router_event! = |db, source, kind, content| Database.execute!(db, Queries.append_router_event({ content, source: Some(source), kind: Some(kind) }))

finish_route! = |db, source, reply| {
	match Database.optional!(db, Queries.route_status({ source: source }))? {
		Some({ routed: 1 }) => return Ok({})
		Some({ routed: 0 }) => {}
		_ => return Err(SourceNotFound)
	}
	Database.execute!(db, Queries.insert_router_reply({ reply, source: Some(source) }))?
	Database.execute!(db, Queries.mark_routed({ source: source }))
}

turn_event = |{ event_id, kind, content, tool, call_id, arguments, tool_call_event_id }| match kind {
	"message_received" => Ok(Message(required(content, event_id, "content")?))
	"assistant" => Ok(Assistant(required(content, event_id, "content")?))
	"answer" => Ok(Answer(required(content, event_id, "content")?))
	"turn_finished" => Ok(Finished(required(content, event_id, "content")?))
	"reasoning" => Ok(Reasoning(required(content, event_id, "content")?))
	"tool_call" => Ok(
		Call(
			WorkerCall(event_id),
			{
				name: required(tool, event_id, "tool")?,
				call_id: required(call_id, event_id, "call_id")?,
				arguments: required(arguments, event_id, "arguments")?,
			},
		),
	)
	"tool_result" => Ok(
		ToolResult({
			call_event_id: WorkerCall(required(tool_call_event_id, event_id, "tool_call_event_id")?),
			output: required(content, event_id, "content")?,
		}),
	)
	_ => Err(UnknownEvent(kind))
}

expect {
	result = { event_id: 9.I64, kind: "tool_result", content: Some(""), tool: None, call_id: None, arguments: None, tool_call_event_id: Some(7.I64) }
	turn_event(result) == Ok(ToolResult({ call_event_id: WorkerCall(7), output: "" })) and
		turn_event({ ..result, content: None }) == Err(MissingEventField(9, "content")) and
			turn_event({ ..result, tool_call_event_id: None }) == Err(MissingEventField(9, "tool_call_event_id"))
}

router_audit_event = |{ id, role, router_turn_kind, content, source_chat_event_id, worker_outcome_event_id, created_at }| {
	kind = match router_turn_kind {
		Some(name) => name
		None if worker_outcome_event_id != None => "worker_update"
		None if source_chat_event_id != None => "router_reply"
		None => role
	}
	turn_id = match router_turn_kind {
		Some("turn_started") => Some(id)
		_ => source_chat_event_id
	}
	{
		id,
		kind,
		content: Some(content),
		parent_id: None,
		turn_id,
		source_chat_event_id,
		worker_outcome_event_id,
		tool_call_event_id: None,
		tool: None,
		call_id: None,
		arguments: None,
		created_at,
	}
}

worker_audit_event = |{ id, kind, content, parent_id, turn_id, source_chat_event_id, tool_call_event_id, tool, call_id, arguments, created_at }| {
	id,
	kind,
	content,
	parent_id,
	turn_id,
	source_chat_event_id,
	worker_outcome_event_id: None,
	tool_call_event_id,
	tool,
	call_id,
	arguments,
	created_at,
}

worker_session = |{ id, title, auto_title, created_at, updated_at, deleted_at, summary, .. }| { id, kind: "worker", title, auto_title, created_at, updated_at, deleted_at, summary }

insert_input! : Sqlite.Connection, Str, Str, I64 => Try(I64, Storage.Error)
insert_input! = |db, session, text, source| {
	if text.trim().is_empty() {
		return Err(EmptyInstruction)
	}
	_ = Database.one!(db, Queries.require_live_session({ id: session }))?
	{ event_id } = Database.one!(db, Queries.insert_input({ session, content: Some(text), source: Some(source) }))?
	Ok(event_id)
}

attach_input! = |db, input, parent, turn| {
	row = Database.one!(db, Queries.attach_input({ input, parent: Some(parent), turn: Some(turn) }))?
	required(row.content, input, "content")
}

has_pending! = |db, session, turn| {
	row = Database.optional!(db, Queries.pending_message({ session, turn: Some(turn) }))?
	Ok(row != None)
}

turn_tail! = |db, turn| match Database.optional!(db, Queries.turn_tail({ turn: Some(turn) }))? {
	Some({ event_id }) => Ok(event_id)
	None => Ok(turn)
}

append_text! = |db, session, turn, kind, content| {
	parent = turn_tail!(db, turn)?
	Database.execute!(db, Queries.append_text({ session, kind, content: Some(content), turn: Some(turn), parent: Some(parent) }))
}

finish_worker_turn! = |db, turn, answer| {
	parent = turn_tail!(db, turn)?
	match Database.optional!(db, Queries.finish_turn({ turn, answer: Some(answer), parent: Some(parent) }))? {
		Some(_) => Ok({})
		None => Err(TurnNotFound(turn))
	}
}

initialize! : Sqlite.Connection, Migrations.Target => Try({}, Storage.Error)
initialize! = |db, target| {
	applied = Migrations.applied!(db)?
	changes = Migrations.plan(MigrationRegistry.entries, applied, target).map_err(|why| MigrationFailed(why))?
	Sqlite.enable_wal!(db).map_err(Database.connection_error)?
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
