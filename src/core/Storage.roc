import pf.Sqlite
import OpenAI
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

	Incoming : { id : I64, role : Str, content : Str }
	attach_router_messages! : Storage, I64, List(Incoming) => Try(List(Message), Error)
	attach_router_messages! = |Storage.{ db, .. }, source, batch| transaction!(
		db,
		|| {
			for entry in batch {
				Database.execute!(db, Queries.attach_router_message({ source: Some(source), message_id: entry.id }))?
			}
			# An input may arrive during a tool call. Replay it after the result, where it was consumed.
			messages = batch.map(|{ role, content, .. }| { role, content })
			append_router_event!(db, source, "inbox", Json.to_str(messages))?
			Ok(messages)
		},
	)

	accept_router_block! = |Storage.{ db, .. }, source, response| append_router_event!(db, source, "model_response", response)

	finish_router_call! : Storage, I64, Str, Str => Try({}, Error)
	finish_router_call! = |Storage.{ db, .. }, source, call_id, output| append_router_event!(db, source, "tool_result", Json.to_str({ call_id, output }))

	append_user_message! : Storage, Str => Try(I64, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || Database.one!(db, Queries.insert_user_message({ message: message })).map_ok(|row| row.id))

	append_session_message! : Storage, Str, Str => Try(I64, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			{ id } = Database.one!(db, Queries.insert_direct_message({ message: message }))?
			insert_input!(db, session, message, id)
		},
	)

	queue_summary! : Storage, Str, Str => Try(Incoming, Error)
	queue_summary! = |Storage.{ db, .. }, session_id, summary| {
		if summary.trim().is_empty() {
			return Err(EmptyInstruction)
		}
		content = Json.to_str({ session_id, summary })
		{ id } = Database.one!(db, Queries.queue_summary({ content: content }))?
		Ok({ id, role: "worker", content })
	}

	pending_sessions! : Storage => Try(List(Str), Error)
	pending_sessions! = |Storage.{ db, .. }| {
		rows = Database.many!(db, Queries.pending_sessions({ router: router_session.id }))?
		Ok(rows.map(|row| row.session_id))
	}

	pending_routes! = |Storage.{ db, .. }| Database.many!(db, Queries.pending_routes())
	interrupted_turn! = |Storage.{ db, .. }, session| Database.optional!(db, Queries.interrupted_turn({ session: session }))

	create_worker! = |Storage.{ db, .. }, source, session, text| transaction!(
		db,
		|| {
			Database.execute!(db, Queries.create_session({ id: session }))?
			insert_input!(db, session, text, source)
		},
	)

	send_input! = |Storage.{ db, .. }, source, session, text| transaction!(db, || insert_input!(db, session, text, source))

	finish_route! = |Storage.{ db, .. }, source, text| transaction!(db, || close_route!(db, source, text))

	claim_input! : Storage, Str, I64 => Try(I64, Error)
	claim_input! = |Storage.{ db, .. }, session_id, event_id| transaction!(
		db,
		|| {
			match Database.optional!(db, Queries.claim_input({ input: event_id, session: session_id }))? {
				None => Err(InputUnavailable)
				Some({ event_id: turn_id }) => {
					_ = attach_input!(db, event_id, turn_id, turn_id)?
					Ok(turn_id)
				}
			}
		},
	)

	pending_messages! : Storage, Str => Try(List(Incoming), Error)
	pending_messages! = |Storage.{ db, .. }, session| {
		rows = Database.many!(db, Queries.pending_messages({ session: session }))?
		var $inbox = []
		for { event_id, content } in rows {
			text = required(content, event_id, "content")?
			$inbox = $inbox.append({ id: event_id, role: "user", content: text })
		}
		Ok($inbox)
	}

	ToolCall : OpenAI.ToolCall
	CallId : [WorkerCall(I64), RouterCall(Str)]
	PendingCall : { name : Str, call_id : Str, arguments : Str, event_id : CallId }
	BlockItem : [Assistant(Str), Answer(Str), Reasoning(OpenAI.ReasoningItem), Call(ToolCall)]
	TurnEvent : [Message(Str), Assistant(Str), Answer(Str), Reasoning(OpenAI.ReasoningItem), Call(CallId, ToolCall), ToolResult({ call_event_id : CallId, output : Str }), Finished(Str)]

	turn_events! : Storage, I64 => Try(List(TurnEvent), Error)
	turn_events! = |Storage.{ db, .. }, turn| {
		rows = Database.many!(db, Queries.turn_events({ turn: Some(turn) }))?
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

	attach_messages! : Storage, I64, List(Incoming) => Try(List(Str), Error)
	attach_messages! = |Storage.{ db, .. }, turn, batch| transaction!(
		db,
		|| {
			var $parent = turn_tail!(db, turn)?
			for entry in batch {
				_ = attach_input!(db, entry.id, $parent, turn)?
				$parent = entry.id
			}
			Ok(batch.map(|entry| entry.content))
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

append_router_event! = |db, source, kind, content| Database.execute!(db, Queries.append_router_event({ content, source: Some(source), kind: Some(kind) }))

close_route! = |db, source, reply| {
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
