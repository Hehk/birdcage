import pf.Sqlite
import OpenAI
import Database
import Queries
import Migrations
import MigrationRegistry

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, EmptyInstruction, NotFound, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), MissingEventField(I64, Str), TurnNotFound(I64), CallNotFound(I64), MigrationFailed(Str)]
	Message : { role : Str, content : Str }
	Option(a) : Queries.Option(a)
	SessionInfo : { id : Str, kind : Str, title : Option(Str), auto_title : Str, created_at : Str, updated_at : Str, deleted_at : Option(Str), summary : Str }
	SessionCursor : { activity : I64, id : Str }
	AuditEvent : {
		id : I64,
		kind : Str,
		message_role : Option(Str),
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

	Incoming : { id : I64, role : Str, content : Str }
	RouterEvent : [ModelResponse(Str), ToolResult(Str), Inbox(Message)]
	router_log! : Storage, I64 => Try(List(RouterEvent), Error)
	router_log! = |Storage.{ db, .. }, turn| {
		rows = Database.many!(db, Queries.router_log({ turn: Some(turn) }))?
		var $events = []
		for row in rows {
			content = required(row.content, row.event_id, "content")?
			event = match row.kind {
				"model_response" => ModelResponse(content)
				"tool_result" => ToolResult(content)
				"message_received" => Inbox({ role: required(row.message_role, row.event_id, "message role")?, content })
				kind => return Err(UnknownEvent(kind))
			}
			$events = $events.append(event)
		}
		Ok($events)
	}

	accept_router_block! : Storage, I64, Str => Try(I64, Error)
	accept_router_block! = |Storage.{ db, .. }, turn, response| {
		source = router_source!(db, turn)?
		append_router_step!(db, turn, "model_response", response)?
		Ok(source)
	}

	finish_router_call! : Storage, I64, Str, Str => Try({}, Error)
	finish_router_call! = |Storage.{ db, .. }, turn, call_id, output| append_router_step!(db, turn, "tool_result", Json.to_str({ call_id, output }))

	append_user_message! : Storage, Str => Try(I64, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || receive!(db, router_session_id, "user", message, None))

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
		id = receive!(db, router_session_id, "worker", content, None)?
		Ok({ id, role: "worker", content })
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

	finish_route! = |Storage.{ db, .. }, turn, reply| append_router_step!(db, turn, "turn_finished", reply)

	claim_input! : Storage, Str, I64 => Try(I64, Error)
	claim_input! = |Storage.{ db, .. }, session_id, event_id| transaction!(
		db,
		|| {
			match Database.optional!(db, Queries.claim_input({ input: event_id, session: session_id }))? {
				None => Err(InputUnavailable)
				Some({ event_id: turn_id }) => {
					attach_input!(db, event_id, turn_id, turn_id)?
					Ok(turn_id)
				}
			}
		},
	)

	load_turn! : Storage, Str => Try({ id : I64, opening : Incoming, inbox : List(Incoming) }, Error)
	load_turn! = |storage, session| {
		Storage.{ db, .. } = storage
		rows = Database.many!(db, Queries.pending_messages({ session: session }))?
		var $inbox = []
		for { event_id, message_role, content } in rows {
			$inbox = $inbox.append(incoming(event_id, message_role, content)?)
		}
		match Database.optional!(db, Queries.interrupted_turn({ session: session }))? {
			Some({ turn_id, input_id, role, content }) => Ok({ id: turn_id, opening: incoming(input_id, role, content)?, inbox: $inbox })
			None => match $inbox {
				[] => Err(InputUnavailable)
				[opening, .. as inbox] => Ok({ id: storage.claim_input!(session, opening.id)?, opening, inbox })
			}
		}
	}

	ToolCall : OpenAI.ToolCall
	CallId : [WorkerCall(I64), RouterCall(Str)]
	PendingCall : { name : Str, call_id : Str, arguments : Str, event_id : CallId }
	BlockItem : [Assistant(Str), Answer(Str), Reasoning(OpenAI.ReasoningItem), Call(ToolCall)]
	TurnEvent : [Message(Str), Assistant(Str), Answer(Str), Reasoning(OpenAI.ReasoningItem), Call(CallId, ToolCall), ToolResult({ call_event_id : CallId, output : Str }), Finished(Str)]

	turn_events! : Storage, I64 => Try(List(TurnEvent), Error)
	turn_events! = |Storage.{ db, .. }, turn| {
		rows = Database.many!(db, Queries.turn_events({ turn: turn }))?
		var $events = []
		for row in rows {
			$events = $events.append(turn_event(row)?)
		}
		Ok($events)
	}

	accept_block! : Storage, Str, I64, List(BlockItem) => Try(List(CallId), Error)
	accept_block! = |Storage.{ db, .. }, session, turn, items| transaction!(
		db,
		|| {
			var $queue = []
			for item in items {
				match item {
					Assistant(text) => append_text!(db, session, turn, "assistant", text)?
					Answer(text) => append_text!(db, session, turn, "answer", text)?
					Reasoning(reasoning) => append_text!(db, session, turn, "reasoning", Json.to_str(reasoning))?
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
			Ok($queue)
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

	attach_messages! : Storage, I64, List(Incoming) => Try({}, Error)
	attach_messages! = |Storage.{ db, .. }, turn, batch| transaction!(
		db,
		|| {
			var $parent = turn_tail!(db, turn)?
			for entry in batch {
				attach_input!(db, entry.id, $parent, turn)?
				$parent = entry.id
			}
			Ok({})
		},
	)

	needs_initial_metadata! : Storage, Str, I64 => Try(Bool, Error)
	needs_initial_metadata! = |Storage.{ db, .. }, session, turn| {
		row = Database.optional!(db, Queries.needs_initial_metadata({ session, turn }))?
		Ok(row != None)
	}

	save_initial_metadata! : Storage, Str, Str, Str => Try({}, Error)
	save_initial_metadata! = |Storage.{ db, .. }, session, title, summary| transaction!(db, || Database.execute!(db, Queries.save_initial_metadata({ session, title, summary })))

	finish_turn! : Storage, Str, I64, Str => Try({}, Error)
	finish_turn! = |Storage.{ db, .. }, session, turn, answer| transaction!(
		db,
		|| {
			if !answer.is_empty() {
				append_text!(db, session, turn, "assistant", answer)?
			}
			finish_worker_turn!(db, turn, answer)
		},
	)

	fail_worker_turn! = |Storage.{ db, .. }, turn, detail| transaction!(db, || finish_worker_turn!(db, turn, detail))

	prior_messages! : Storage, Str, I64 => Try(List(Message), Error)
	prior_messages! = |Storage.{ db, .. }, session, turn| {
		_ = Database.one!(db, Queries.require_worker({ id: session }))?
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

	recent_chat! : Storage, I64 => Try(List(Message), Error)
	recent_chat! = |Storage.{ db, .. }, before_id| Database.many!(db, Queries.recent_chat({ before_id: before_id }))

	search_sessions! : Storage, Str => Try(List(Candidate), Error)
	search_sessions! = |Storage.{ db, .. }, query| Database.many!(db, Queries.routing_candidates({ term: query.trim() }))

	Dialogue : { turn_id : I64, kind : Str, content : Str }
	read_turns! : Storage, Str, U32, U32 => Try(List(Dialogue), Error)
	read_turns! = |Storage.{ db, .. }, session, offset, count| {
		_ = Database.one!(db, Queries.require_worker({ id: session }))?
		Database.many!(db, Queries.read_turns({ session, turn_count: count.to_i64(), turn_offset: offset.to_i64() }))
	}

	error_message : Error -> Str
	error_message = |error| match error {
		EmptyInstruction => "Expected a nonempty instruction"
		NotFound => "Session not found"
		InputUnavailable => "Input is missing or already consumed"
		UnexpectedRow => "Unexpected SQLite row"
		DecodeFailed(name) => "Unexpected SQLite row for ${name}"
		UnknownEvent(kind) => "Unexpected turn event: ${kind}"
		MissingEventField(id, field) => "Event ${id.to_str()} is missing ${field}"
		TurnNotFound(id) => "Turn ${id.to_str()} not found"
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

router_source! = |db, turn| Database.one!(db, Queries.router_source({ turn: turn })).map_ok(|row| row.input_id)

turn_event = |{ event_id, kind, content, tool, call_id, arguments, tool_call_event_id }| match kind {
	"message_received" => Ok(Message(required(content, event_id, "content")?))
	"assistant" => Ok(Assistant(required(content, event_id, "content")?))
	"answer" => Ok(Answer(required(content, event_id, "content")?))
	"turn_finished" => Ok(Finished(required(content, event_id, "content")?))
	"reasoning" => {
		json = required(content, event_id, "content")?
		item : OpenAI.ReasoningItem
		item = Json.parse(json).map_err(|_| DecodeFailed("reasoning"))?
		Ok(Reasoning(item))
	}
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

expect {
	item : OpenAI.ReasoningItem
	item = { id: "r", encrypted_content: "secret", summary: [{ type: "summary_text", text: "plan" }] }
	row = { event_id: 7.I64, kind: "reasoning", content: Some(Json.to_str(item)), tool: None, call_id: None, arguments: None, tool_call_event_id: None }
	turn_event(row) == Ok(Reasoning(item)) and turn_event({ ..row, content: Some("{}") }) == Err(DecodeFailed("reasoning"))
}

incoming = |id, role, content| Ok({ id, role: required(role, id, "message role")?, content: required(content, id, "content")? })

receive! = |db, session, role, content, source| Database.one!(db, Queries.insert_input({ session, role: Some(role), content: Some(content), source })).map_ok(|row| row.event_id)

append_router_step! = |db, turn, kind, content| transaction!(
	db,
	|| {
		parent = turn_tail!(db, turn)?
		step = Queries.append_router_event({ kind, content: Some(content), turn, parent: Some(parent) })
		match Database.optional!(db, step)? {
			Some(_) => Ok({})
			None if kind == "turn_finished" => Database.one!(db, Queries.finished_router_turn({ turn: Some(turn) })).map_ok(|_| {})
			None => Err(TurnNotFound(turn))
		}
	},
)

insert_input! : Sqlite.Connection, Str, Str, I64 => Try(I64, Storage.Error)
insert_input! = |db, session, text, source| {
	if text.trim().is_empty() {
		return Err(EmptyInstruction)
	}
	_ = Database.one!(db, Queries.require_live_worker({ id: session }))?
	receive!(db, session, "user", text, Some(source))
}

attach_input! = |db, input, parent, turn| Database.one!(db, Queries.attach_input({ input, parent: Some(parent), turn })).map_ok(|_| {})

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
