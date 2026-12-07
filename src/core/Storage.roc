import pf.Sqlite

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Error), NotFound, SourceNotFound, InputUnavailable, UnexpectedRow, InvalidMigration]
	Message : { role : Str, content : Str }
	SessionInfo : { id : Str, kind : Str, title : Str, auto_title : Str, created_at : Str, updated_at : Str, deleted_at : Str, summary : Str }
	SessionCursor : { activity : Str, id : Str }
	AuditEvent : {
		id : Str,
		kind : Str,
		content : Str,
		parent_id : Str,
		turn_id : Str,
		source_chat_event_id : Str,
		source_router_event_id : Str,
		worker_outcome_event_id : Str,
		tool_call_event_id : Str,
		tool : Str,
		call_id : Str,
		arguments : Str,
		created_at : Str,
	}
	ChatMessage : { role : Str, content : Str, session_id ?: Str }
	Candidate : { id : Str, title : Str, summary : Str, opening : Str, latest_outcome : Str, active_instruction : Str, active_turn_id : Str }
	Event : [Assistant(Str), ToolResult({ event_id : Str, identity : Str, tool : Str, call_id : Str, content : Str })]

	open! : Str => Try(Storage, Error)
	open! = |directory| {
		db = Sqlite.open!("${directory}/sessions.sqlite3").map_err(|error| DatabaseFailed(error))?
		match initialize!(db) {
			Ok({}) => Ok(Storage.{ db, directory })
			Err(error) => {
				_ = Sqlite.close!(db)
				Err(error)
			}
		}
	}

	QueuedInstruction : { session_id : Str, create_session : Bool, text : Str, turn_id : Str }
	QueuedInput : { session_id : Str, event_id : Str }
	ClaimedInput : { turn_id : Str, text : Str }

	append_user_message! : Storage, Str => Try(Str, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || insert_user_message!(db, message))

	append_session_message! : Storage, Str, Str => Try(Str, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			source = insert_id!(db, "INSERT INTO chat_events (role, content, routed, created_at) VALUES ('user', ?1, 1, ${utc_now_sql}) RETURNING CAST(id AS TEXT)", [message])?
			_ = insert_input!(db, session, message, source, "")?
			Ok(source)
		},
	)

	recoverable_sources! = |Storage.{ db, .. }| query!(db, "SELECT id FROM chat_events WHERE role = 'user' AND routed = 0 UNION SELECT source_chat_event_id FROM worker_session_events WHERE kind = 'message_received' AND parent_id IS NULL AND source_chat_event_id IS NOT NULL ORDER BY 1", [])

	interrupted_turns! : Storage => Try(List({ session_id : Str, turn_id : Str }), Error)
	interrupted_turns! = |Storage.{ db, .. }| query_rows!(
		db,
		"${open_turns_sql} SELECT session_id, event_id FROM open_turns ORDER BY event_id",
		[],
		|statement| {
			session_id = column!(statement, 0)?
			turn_id = column!(statement, 1)?
			Ok({ session_id, turn_id })
		},
	)

	unrouted_content! = |Storage.{ db, .. }, source| query!(db, "SELECT content FROM chat_events WHERE role = 'user' AND routed = 0 AND id = ?1", [source])

	source_inputs! : Storage, Str => Try(List(QueuedInput), Error)
	source_inputs! = |Storage.{ db, .. }, source| query_rows!(
		db,
		"SELECT session_id, event_id FROM worker_session_events WHERE kind = 'message_received' AND parent_id IS NULL AND source_chat_event_id = ?1 ORDER BY event_id",
		[source],
		|statement| {
			session_id = column!(statement, 0)?
			event_id = column!(statement, 1)?
			Ok({ session_id, event_id })
		},
	)

	queue_route_for_source! : Storage, Str, Str, List(QueuedInstruction) => Try(List(QueuedInput), Error)
	queue_route_for_source! = |Storage.{ db, .. }, source, reply, instructions| transaction!(db, || queue_source!(db, source, reply, instructions))

	claim_input! : Storage, QueuedInput => Try(ClaimedInput, Error)
	claim_input! = |Storage.{ db, .. }, input| transaction!(db, || claim_in_turn!(db, input))

	opening_for_turn! = |Storage.{ db, .. }, session, turn| insert_id!(db, "SELECT content FROM worker_session_events WHERE session_id=?1 AND turn_id=?2 AND parent_id=?2 AND kind='message_received' ORDER BY event_id LIMIT 1", [session, turn])

	worker_checkpoint! = |Storage.{ db, .. }, turn| query!(db, "SELECT state FROM worker_codemode_v1 WHERE turn_id = ?1", [turn])

	# Accepting a response and receiving a correction compete for the same SQLite writer.
	accept_block! = |Storage.{ db, .. }, session, turn, items, checkpoint| transaction!(
		db,
		|| {
			if !query!(db, pending_corrections_sql, [session, turn])?.is_empty() {
				return Ok(Superseded)
			}
			var $queue = []
			for item in items {
				match item {
					Text(content) => append_in_turn!(db, session, turn, Assistant(content))?
					Call(call) => {
						event_id = insert_call!(db, session, turn, call)?
						$queue = $queue.append({ name: call.name, call_id: call.call_id, arguments: call.arguments, event_id })
					}
				}
			}
			save_checkpoint!(db, turn, checkpoint($queue))?
			Ok(Accepted($queue))
		},
	)

	# Only needed to finish work queued by older workers that logged calls one at a time.
	begin_call! = |Storage.{ db, .. }, session, turn, call, checkpoint| transaction!(
		db,
		|| {
			event = insert_call!(db, session, turn, call)?
			save_checkpoint!(db, turn, checkpoint(event))?
			Ok(event)
		},
	)

	legacy_active_event! = |Storage.{ db, .. }, session, turn, call| insert_id!(db, "SELECT CAST(event_id AS TEXT) FROM worker_session_events WHERE session_id=?1 AND turn_id=?2 AND kind='tool_call' AND tool=?3 AND call_id=?4 AND arguments=?5 ORDER BY event_id DESC LIMIT 1", [session, turn, call.name, call.call_id, call.arguments])

	Cleanup : { session : Str, event : Str, identity : Str, arguments : Str }
	pending_cleanups! : Storage => Try(List(Cleanup), Error)
	pending_cleanups! = |Storage.{ db, .. }| query_rows!(
		db,
		"SELECT session_id, CAST(event_id AS TEXT), run_identity, arguments FROM worker_session_events WHERE run_identity IS NOT NULL AND run_cleaned_at IS NULL",
		[],
		|row| Ok({ session: column!(row, 0)?, event: column!(row, 1)?, identity: column!(row, 2)?, arguments: column!(row, 3)? }),
	)

	mark_cleaned! = |Storage.{ db, .. }, event, identity| execute!(db, "UPDATE worker_session_events SET run_cleaned_at=${utc_now_sql} WHERE event_id=?1 AND run_identity=?2 AND run_cleaned_at IS NULL", [event, identity])

	save_worker! : Storage, Str, Str, Str, List(Event) => Try({}, Error)
	save_worker! = |Storage.{ db, .. }, session, turn, state, events| transaction!(
		db,
		|| {
			for event in events {
				append_in_turn!(db, session, turn, event)?
			}
			save_checkpoint!(db, turn, state)
		},
	)

	consume_worker_corrections! : Storage, Str, Str, (List(Str) -> Str) => Try(List(Str), Error)
	consume_worker_corrections! = |Storage.{ db, .. }, session, turn, checkpoint| {
		if query!(db, pending_corrections_sql, [session, turn])?.is_empty() {
			return Ok([])
		}
		transaction!(
			db,
			|| {
				texts = take_pending_corrections!(db, session, turn)?
				save_checkpoint!(db, turn, checkpoint(texts))?
				Ok(texts)
			},
		)
	}

	needs_initial_metadata! : Storage, Str, Str => Try(Bool, Error)
	needs_initial_metadata! = |Storage.{ db, .. }, session, turn| {
		matches = query!(db, "SELECT id FROM worker_sessions WHERE id = ?1 AND auto_title = '' AND ?2 = CAST((SELECT min(event_id) FROM worker_session_events WHERE session_id = ?1 AND kind = 'turn_started') AS TEXT)", [session, turn])?
		Ok(!matches.is_empty())
	}

	save_initial_metadata! : Storage, Str, Str, Str => Try({}, Error)
	save_initial_metadata! = |Storage.{ db, .. }, session, auto_title, summary| transaction!(
		db,
		|| execute!(
			db,
			"UPDATE worker_sessions SET auto_title = CASE WHEN auto_title = '' THEN ?2 ELSE auto_title END, summary = CASE WHEN summary = '' THEN ?3 ELSE summary END, updated_at = ${utc_now_sql} WHERE id = ?1 AND ((auto_title = '' AND ?2 != '') OR (summary = '' AND ?3 != ''))",
			[session, auto_title, summary],
		),
	)

	try_finish_turn! : Storage, Str, Str, Str, Str => Try(Bool, Error)
	try_finish_turn! = |Storage.{ db, .. }, session, turn, answer, update| transaction!(
		db,
		|| {
			pending = query!(db, pending_corrections_sql, [session, turn])?
			if pending.is_empty() {
				append_in_turn!(db, session, turn, Assistant(answer))?
				insert_turn_update!(db, turn, answer, update)?
				Ok(True)
			} else {
				Ok(False)
			}
		},
	)

	record_turn_update! : Storage, Str, Str, Str => Try({}, Error)
	record_turn_update! = |Storage.{ db, .. }, turn, answer, update| transaction!(db, || insert_turn_update!(db, turn, answer, update))

	load_messages! : Storage, Str => Try(List(Message), Error)
	load_messages! = |Storage.{ db, .. }, id| {
		require_session!(db, id)?
		query_rows!(
			db,
			"SELECT kind, content FROM worker_session_events WHERE session_id = ?1 AND (kind IN ('user', 'assistant') OR (kind = 'message_received' AND parent_id IS NOT NULL AND turn_id IS NOT NULL)) ORDER BY CASE WHEN kind = 'message_received' THEN max(event_id, turn_id) ELSE event_id END, event_id",
			[id],
			|statement| {
				kind = column!(statement, 0)?
				content = column!(statement, 1)?
				Ok({
					role: if kind == "assistant" {
						"assistant"
					} else {
						"user"
					},
					content,
				})
			},
		)
	}

	router_session : SessionInfo
	router_session = { id: "router", kind: "router", title: "Router", auto_title: "", created_at: "", updated_at: "", deleted_at: "", summary: "" }

	list_sessions! : Storage, SessionCursor, Str => Try(List({ session : SessionInfo, activity : Str }), Error)
	list_sessions! = |Storage.{ db, .. }, after, limit| query_rows!(
		db,
		list_sessions_sql,
		[after.activity, after.id, limit],
		|statement| {
			session = read_worker_session!(statement)?
			activity = column!(statement, 7)?
			Ok({ session, activity })
		},
	)

	session_info! : Storage, Str => Try(SessionInfo, Error)
	session_info! = |Storage.{ db, .. }, id| if id == router_session.id {
		Ok(router_session)
	} else {
		one_session!(db, "SELECT ${worker_session_columns} FROM worker_sessions WHERE id = ?1", [id])
	}

	rename_session! : Storage, Str, Str => Try(SessionInfo, Error)
	rename_session! = |Storage.{ db, .. }, id, title| transaction!(
		db,
		|| one_session!(
			db,
			"UPDATE worker_sessions SET title = nullif(?2, ''), updated_at = CASE WHEN title IS NOT nullif(?2, '') THEN ${utc_now_sql} ELSE updated_at END WHERE id = ?1 AND deleted_at IS NULL RETURNING ${worker_session_columns}",
			[id, title],
		),
	)

	delete_session! : Storage, Str => Try({}, Error)
	delete_session! = |Storage.{ db, .. }, id| transaction!(
		db,
		|| {
			require_session!(db, id)?
			execute!(db, "UPDATE worker_sessions SET deleted_at = ${utc_now_sql}, updated_at = ${utc_now_sql} WHERE id = ?1 AND deleted_at IS NULL", [id])
		},
	)

	session_events! : Storage, Str, Str, Str => Try(List(AuditEvent), Error)
	session_events! = |Storage.{ db, .. }, id, after, limit| if id == router_session.id {
		query_rows!(db, router_events_sql, [after, limit], read_audit_event!)
	} else {
		query_rows!(db, worker_events_sql, [id, after, limit], read_audit_event!)
	}

	recent_chat! : Storage => Try(List(ChatMessage), Error)
	recent_chat! = |Storage.{ db, .. }| query_rows!(db, recent_chat_sql, [], read_chat!)

	routing_candidates! : Storage => Try(List(Candidate), Error)
	routing_candidates! = |Storage.{ db, .. }| query_rows!(
		db,
		routing_candidates_sql,
		[],
		|statement| {
			id = column!(statement, 0)?
			opening = column!(statement, 1)?
			latest_outcome = column!(statement, 2)?
			active_instruction = column!(statement, 3)?
			active_turn_id = column!(statement, 4)?
			title = column!(statement, 5)?
			summary = column!(statement, 6)?
			Ok({ id, title, summary, opening, latest_outcome, active_instruction, active_turn_id })
		},
	)

	error_message : Error -> Str
	error_message = |error| match error {
		NotFound => "Session not found"
		SourceNotFound => "Source chat message not found"
		InputUnavailable => "Worker input is missing or already consumed"
		UnexpectedRow => "Unexpected SQLite row"
		InvalidMigration => "Could not migrate existing session data"
		DatabaseFailed(InvalidConnection) => "Invalid SQLite connection"
		DatabaseFailed(InvalidStatement) => "Invalid SQLite statement"
		DatabaseFailed(SqliteError({ code, detail })) => "SQLite ${Str.inspect(code)}: ${detail}"
	}
}

worker_session_columns : Str
worker_session_columns = "id, coalesce(title, ''), auto_title, created_at, updated_at, coalesce(deleted_at, ''), summary"

utc_now_sql : Str
utc_now_sql = "strftime('%Y-%m-%dT%H:%M:%fZ', 'now')"

list_sessions_sql : Str
list_sessions_sql = Str.join_with(
	[
		"WITH sessions AS (SELECT *, coalesce((SELECT max(event_id) FROM worker_session_events WHERE session_id = worker_sessions.id), 0) AS activity FROM worker_sessions WHERE deleted_at IS NULL)",
		"SELECT ${worker_session_columns}, activity FROM sessions",
		"WHERE ?2 = '' OR activity < CAST(?1 AS INTEGER) OR (activity = CAST(?1 AS INTEGER) AND id > ?2)",
		"ORDER BY activity DESC, id LIMIT ?3",
	],
	"\n",
)

read_worker_session! : Sqlite.Statement => Try(Storage.SessionInfo, Storage.Error)
read_worker_session! = |statement| {
	id = column!(statement, 0)?
	title = column!(statement, 1)?
	auto_title = column!(statement, 2)?
	created_at = column!(statement, 3)?
	updated_at = column!(statement, 4)?
	deleted_at = column!(statement, 5)?
	summary = column!(statement, 6)?
	Ok({ id, kind: "worker", title, auto_title, created_at, updated_at, deleted_at, summary })
}

one_session! : Sqlite.Connection, Str, List(Str) => Try(Storage.SessionInfo, Storage.Error)
one_session! = |db, sql, params| match query_rows!(db, sql, params, read_worker_session!)? {
	[session] => Ok(session)
	[] => Err(NotFound)
	_ => Err(UnexpectedRow)
}

router_events_sql : Str
router_events_sql = Str.join_with(
	[
		"SELECT id, CASE WHEN worker_outcome_event_id IS NOT NULL THEN 'worker_update'",
		"  WHEN source_chat_event_id IS NOT NULL THEN 'router_reply' ELSE role END, content,",
		"  coalesce(parent_id, ''), '', coalesce(source_chat_event_id, ''), '', coalesce(worker_outcome_event_id, ''), '', '', '', created_at, ''",
		"FROM chat_events WHERE id > ?1 ORDER BY id LIMIT ?2",
	],
	"\n",
)

worker_events_sql : Str
worker_events_sql = Str.join_with(
	[
		"SELECT event_id, kind, coalesce(content, ''), coalesce(parent_id, ''), coalesce(turn_id, ''),",
		"  coalesce(source_chat_event_id, ''), coalesce(source_router_event_id, ''), '',",
		"  coalesce(tool, ''), coalesce(call_id, ''), coalesce(arguments, ''), created_at, coalesce(tool_call_event_id, '')",
		"FROM worker_session_events WHERE session_id = ?1 AND event_id > ?2 ORDER BY event_id LIMIT ?3",
	],
	"\n",
)

read_audit_event! : Sqlite.Statement => Try(Storage.AuditEvent, Storage.Error)
read_audit_event! = |statement| {
	id = column!(statement, 0)?
	kind = column!(statement, 1)?
	content = column!(statement, 2)?
	parent_id = column!(statement, 3)?
	turn_id = column!(statement, 4)?
	source_chat_event_id = column!(statement, 5)?
	source_router_event_id = column!(statement, 6)?
	worker_outcome_event_id = column!(statement, 7)?
	tool = column!(statement, 8)?
	call_id = column!(statement, 9)?
	arguments = column!(statement, 10)?
	created_at = column!(statement, 11)?
	tool_call_event_id = column!(statement, 12)?
	Ok({ id, kind, content, parent_id, turn_id, source_chat_event_id, source_router_event_id, worker_outcome_event_id, tool_call_event_id, tool, call_id, arguments, created_at })
}

insert_user_message! : Sqlite.Connection, Str => Try(Str, Storage.Error)
insert_user_message! = |db, message| insert_id!(db, "INSERT INTO chat_events (role, content, created_at) VALUES ('user', ?1, ${utc_now_sql}) RETURNING CAST(id AS TEXT)", [message])

queue_source! : Sqlite.Connection, Str, Str, List(Storage.QueuedInstruction) => Try(List(Storage.QueuedInput), Storage.Error)
queue_source! = |db, source, reply, instructions| {
	status = query!(db, "SELECT routed FROM chat_events WHERE id = ?1 AND role = 'user'", [source])?
	match status {
		["1"] => return Ok([])
		["0"] => {}
		_ => return Err(SourceNotFound)
	}
	var $queued = []
	for { session_id, create_session, text, turn_id } in instructions {
		if create_session {
			execute!(db, "INSERT INTO worker_sessions (id, created_at, updated_at) VALUES (?1, ${utc_now_sql}, ${utc_now_sql})", [session_id])?
		}
		event_id = insert_input!(db, session_id, text, source, turn_id)?
		$queued = $queued.append({ session_id, event_id })
	}
	execute!(db, "INSERT INTO chat_events (role, content, source_chat_event_id, created_at) VALUES ('assistant', ?1, ?2, ${utc_now_sql})", [reply, source])?
	execute!(db, "UPDATE chat_events SET routed = 1 WHERE id = ?1", [source])?
	Ok($queued)
}

insert_input! : Sqlite.Connection, Str, Str, Str, Str => Try(Str, Storage.Error)
insert_input! = |db, session, text, source, target_turn| {
	active = query!(db, "SELECT id FROM worker_sessions WHERE id = ?1 AND deleted_at IS NULL", [session])?
	if active.is_empty() {
		return Err(NotFound)
	}
	insert_id!(db, "INSERT INTO worker_session_events (session_id, kind, content, source_chat_event_id, turn_id, created_at) VALUES (?1, 'message_received', ?2, ?3, nullif(?4, ''), ${utc_now_sql}) RETURNING CAST(event_id AS TEXT)", [session, text, source, target_turn])
}

pending_corrections_sql : Str
pending_corrections_sql = "SELECT content FROM worker_session_events WHERE session_id = ?1 AND turn_id = ?2 AND kind = 'message_received' AND parent_id IS NULL ORDER BY event_id"

take_pending_corrections! : Sqlite.Connection, Str, Str => Try(List(Str), Storage.Error)
take_pending_corrections! = |db, session, turn| {
	ids = query!(db, "SELECT event_id FROM worker_session_events WHERE session_id = ?1 AND turn_id = ?2 AND kind = 'message_received' AND parent_id IS NULL ORDER BY event_id", [session, turn])?
	var $parent = turn_tail!(db, turn)?
	var $texts = []
	for id in ids {
		text = insert_id!(db, "UPDATE worker_session_events SET parent_id = ?2 WHERE event_id = ?1 RETURNING content", [id, $parent])?
		$parent = id
		$texts = $texts.append(text)
	}
	Ok($texts)
}

turn_tail! : Sqlite.Connection, Str => Try(Str, Storage.Error)
turn_tail! = |db, turn| insert_id!(
	db,
	"SELECT coalesce((SELECT e.event_id FROM worker_session_events e WHERE e.turn_id = ?1 AND e.parent_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM worker_session_events child WHERE child.parent_id = e.event_id) ORDER BY e.event_id DESC LIMIT 1), ?1)",
	[turn],
)

insert_call! = |db, session, turn, call| {
	parent = turn_tail!(db, turn)?
	insert_id!(db, "INSERT INTO worker_session_events(session_id,kind,tool,call_id,arguments,turn_id,parent_id,created_at) VALUES (?1,'tool_call',?2,?3,?4,?5,?6,${utc_now_sql}) RETURNING CAST(event_id AS TEXT)", [session, call.name, call.call_id, call.arguments, turn, parent])
}

append_in_turn! : Sqlite.Connection, Str, Str, Storage.Event => Try({}, Storage.Error)
append_in_turn! = |db, id, turn, event| {
	parent = turn_tail!(db, turn)?
	match event {
		Assistant(content) => execute!(db, "INSERT INTO worker_session_events (session_id, kind, content, turn_id, parent_id, created_at) VALUES (?1, 'assistant', ?2, ?3, ?4, ${utc_now_sql})", [id, content, turn, parent])
		ToolResult({ event_id, identity, tool, call_id, content }) => {
			# Authorize cleanup only in the transaction that commits the result and next checkpoint.
			_ = insert_id!(db, "UPDATE worker_session_events SET run_identity=?1 WHERE event_id=?2 AND session_id=?3 AND turn_id=?4 AND kind='tool_call' AND tool=?5 AND call_id=?6 AND run_identity IS NULL RETURNING CAST(event_id AS TEXT)", [identity, event_id, id, turn, tool, call_id])?
			execute!(db, "INSERT INTO worker_session_events (session_id, kind, tool, call_id, content, turn_id, parent_id, tool_call_event_id, created_at) VALUES (?1, 'tool_result', ?2, ?3, ?4, ?5, ?6, ?7, ${utc_now_sql})", [id, tool, call_id, content, turn, parent, event_id])
		}
	}
}

save_checkpoint! = |db, turn, state| execute!(db, "INSERT INTO worker_codemode_v1(turn_id,state) VALUES (?1,?2) ON CONFLICT(turn_id) DO UPDATE SET state=excluded.state", [turn, state])

insert_turn_update! : Sqlite.Connection, Str, Str, Str => Try({}, Storage.Error)
insert_turn_update! = |db, turn, answer, update| {
	execute!(db, "DELETE FROM worker_codemode_v1 WHERE turn_id=?1", [turn])?
	parent = turn_tail!(db, turn)?
	outcome = insert_id!(db, "INSERT INTO worker_session_events (session_id, kind, turn_id, content, parent_id, created_at) SELECT session_id, 'turn_finished', event_id, ?2, ?3, ${utc_now_sql} FROM worker_session_events WHERE event_id = ?1 AND kind = 'turn_started' RETURNING CAST(event_id AS TEXT)", [turn, answer, parent])?
	execute!(db, "INSERT INTO chat_events (role, content, worker_outcome_event_id, created_at) VALUES ('assistant', ?1, ?2, ${utc_now_sql})", [update, outcome])
}

claim_in_turn! : Sqlite.Connection, Storage.QueuedInput => Try(Storage.ClaimedInput, Storage.Error)
claim_in_turn! = |db, { session_id, event_id }| {
	open = query!(db, "SELECT 1 FROM worker_codemode_v1 c JOIN worker_session_events e ON e.event_id=c.turn_id WHERE e.session_id=?1 LIMIT 1", [session_id])?
	if !open.is_empty() {
		return Err(InputUnavailable)
	}
	turn_id = insert_id!(db, "INSERT INTO worker_session_events (session_id, kind, created_at) SELECT session_id, 'turn_started', ${utc_now_sql} FROM worker_session_events WHERE event_id = ?1 AND session_id = ?2 AND kind = 'message_received' AND parent_id IS NULL RETURNING CAST(event_id AS TEXT)", [event_id, session_id]).map_err(
		|error| match error {
			UnexpectedRow => InputUnavailable
			_ => error
		},
	)?
	text = insert_id!(db, "UPDATE worker_session_events SET turn_id = ?2, parent_id = ?2 WHERE event_id = ?1 RETURNING content", [event_id, turn_id])?
	save_checkpoint!(db, turn_id, "")?
	Ok({ turn_id, text })
}

read_chat! : Sqlite.Statement => Try(Storage.ChatMessage, Storage.Error)
read_chat! = |statement| {
	role = column!(statement, 0)?
	content = column!(statement, 1)?
	has_session = column!(statement, 2)?
	if has_session == "1" {
		session_id = column!(statement, 3)?
		Ok({ role, content, session_id })
	} else {
		Ok({ role, content })
	}
}

recent_chat_sql : Str
recent_chat_sql = Str.join_with(
	[
		"WITH recent AS (SELECT * FROM chat_events WHERE role != 'user' OR routed = 1 ORDER BY id DESC LIMIT 20)",
		"SELECT recent.role, substr(recent.content, 1, 2000), outcome.session_id IS NOT NULL, outcome.session_id",
		"FROM recent",
		"LEFT JOIN worker_session_events AS outcome ON outcome.event_id = recent.worker_outcome_event_id",
		"ORDER BY recent.id",
	],
	"\n",
)

open_turns_sql : Str
open_turns_sql = Str.join_with(
	[
		"WITH open_turns AS (",
		"  SELECT started.session_id, started.event_id FROM worker_session_events AS started",
		"  WHERE started.kind = 'turn_started' AND NOT EXISTS (",
		"    SELECT 1 FROM worker_session_events AS finished",
		"    WHERE finished.kind = 'turn_finished' AND finished.turn_id = started.event_id))",
	],
	"\n",
)

routing_candidates_sql : Str
routing_candidates_sql = Str.join_with(
	[
		open_turns_sql,
		"SELECT session.id, substr(coalesce(first.content, ''), 1, 2000),",
		"  substr(coalesce(outcome.content, last.content, ''), 1, 2000),",
		"  substr(coalesce(active_input.content, ''), 1, 2000), coalesce(CAST(active.event_id AS TEXT), ''),",
		"  substr(coalesce(session.title, session.auto_title), 1, 120), substr(session.summary, 1, 2000)",
		"FROM worker_sessions AS session",
		"LEFT JOIN open_turns AS active ON active.event_id = (",
		"  SELECT event_id FROM open_turns WHERE session_id = session.id ORDER BY event_id DESC LIMIT 1)",
		"LEFT JOIN worker_session_events AS active_input ON active_input.event_id = (",
		"  SELECT event_id FROM worker_session_events WHERE session_id = session.id",
		"  AND kind = 'message_received' AND parent_id IS NOT NULL AND turn_id = active.event_id ORDER BY event_id DESC LIMIT 1)",
		"LEFT JOIN worker_session_events AS outcome ON outcome.event_id = (",
		"  SELECT event_id FROM worker_session_events WHERE session_id = session.id AND kind = 'turn_finished'",
		"  ORDER BY event_id DESC LIMIT 1)",
		"LEFT JOIN worker_session_events AS first ON first.event_id = (",
		"  SELECT event.event_id FROM worker_session_events AS event WHERE event.session_id = session.id",
		"  AND (event.kind = 'user' OR (event.kind = 'message_received' AND event.parent_id IS NOT NULL AND event.turn_id IS NOT NULL))",
		"  ORDER BY event.event_id LIMIT 1)",
		"LEFT JOIN worker_session_events AS last ON outcome.event_id IS NULL AND last.event_id = (",
		"  SELECT event_id FROM worker_session_events WHERE session_id = session.id AND kind = 'assistant'",
		"  ORDER BY event_id DESC LIMIT 1)",
		"WHERE session.deleted_at IS NULL AND first.event_id IS NOT NULL",
		"ORDER BY active.event_id IS NOT NULL DESC, coalesce((SELECT max(event_id) FROM worker_session_events WHERE session_id = session.id), 0) DESC, session.id",
		"LIMIT max(20, (SELECT count(DISTINCT session_id) FROM open_turns))",
	],
	"\n",
)

initialize! : Sqlite.Connection => Try({}, Storage.Error)
initialize! = |db| {
	Sqlite.enable_wal!(db).map_err(|error| DatabaseFailed(error))?
	# Table rebuilds must not invalidate incoming references mid-migration.
	Sqlite.exec!(db, "PRAGMA foreign_keys = OFF;").map_err(|error| DatabaseFailed(error))?
	transaction!(
		db,
		|| {
			legacy = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name IN ('sessions', 'session_events')", [])?
			# TODO: This migration bit ai wrote is cursed, refactor it to a real migration system

			if !legacy.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE sessions RENAME TO worker_sessions; ALTER TABLE session_events RENAME TO worker_session_events;").map_err(|error| DatabaseFailed(error))?
			}
			legacy_chat = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name = 'chat_messages'", [])?
			if !legacy_chat.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE chat_messages RENAME TO chat_events").map_err(|error| DatabaseFailed(error))?
			}
			Sqlite.exec!(db, schema).map_err(|error| DatabaseFailed(error))?
			legacy_payload = query!(db, "SELECT name FROM pragma_table_info('worker_session_events') WHERE name = 'payload'", [])?
			if !legacy_payload.is_empty() {
				migrate_event_columns!(db)?
			}
			turn_column = query!(db, "SELECT name FROM pragma_table_info('worker_session_events') WHERE name = 'turn_id'", [])?
			if turn_column.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE worker_session_events ADD COLUMN turn_id INTEGER REFERENCES worker_session_events(event_id)").map_err(|error| DatabaseFailed(error))?
			}
			old_outcomes = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name = 'worker_outcomes'", [])?
			if !old_outcomes.is_empty() {
				check_references!(db)?
				Sqlite.exec!(db, migrate_outcomes).map_err(|error| DatabaseFailed(error))?
			}
			source_column = query!(db, "SELECT name FROM pragma_table_info('worker_session_events') WHERE name = 'source_chat_event_id'", [])?
			if source_column.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE worker_session_events ADD COLUMN source_chat_event_id INTEGER REFERENCES chat_events(id)").map_err(|error| DatabaseFailed(error))?
			}
			routed_column = query!(db, "SELECT name FROM pragma_table_info('chat_events') WHERE name = 'routed'", [])?
			if routed_column.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE chat_events ADD COLUMN routed INTEGER NOT NULL DEFAULT 0 CHECK (routed IN (0, 1))").map_err(|error| DatabaseFailed(error))?
			}
			old_routes = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name = 'router_events'", [])?
			if !old_routes.is_empty() {
				check_references!(db)?
				Sqlite.exec!(db, "UPDATE chat_events SET routed = 1 WHERE id IN (SELECT source_chat_message_id FROM router_events)").map_err(|error| DatabaseFailed(error))?
				old_route_column = query!(db, "SELECT name FROM pragma_table_info('worker_session_events') WHERE name = 'router_event_id'", [])?
				if !old_route_column.is_empty() {
					Sqlite.exec!(db, "UPDATE worker_session_events SET source_chat_event_id = (SELECT source_chat_message_id FROM router_events WHERE id = router_event_id) WHERE router_event_id IS NOT NULL; ALTER TABLE worker_session_events DROP COLUMN router_event_id;").map_err(|error| DatabaseFailed(error))?
				}
				Sqlite.exec!(db, "DROP TABLE router_events").map_err(|error| DatabaseFailed(error))?
				check_references!(db)?
			}
			old_turns = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name = 'worker_turns'", [])?
			if !old_turns.is_empty() {
				Sqlite.exec!(db, migrate_turns).map_err(|error| DatabaseFailed(error))?
				check_references!(db)?
			}
			metadata_columns = query!(db, "SELECT name FROM pragma_table_info('worker_sessions')", [])?
			if !metadata_columns.contains("auto_title") {
				if metadata_columns.contains("title") {
					execute!(db, "ALTER TABLE worker_sessions RENAME COLUMN title TO auto_title", [])?
				} else {
					execute!(db, "ALTER TABLE worker_sessions ADD COLUMN auto_title TEXT NOT NULL DEFAULT ''", [])?
				}
				execute!(db, "ALTER TABLE worker_sessions ADD COLUMN title TEXT", [])?
			}
			if !metadata_columns.contains("summary") {
				execute!(db, "ALTER TABLE worker_sessions ADD COLUMN summary TEXT NOT NULL DEFAULT ''", [])?
			}
			if !metadata_columns.contains("deleted_at") {
				execute!(db, "ALTER TABLE worker_sessions ADD COLUMN deleted_at TEXT", [])?
			}
			chat_columns = query!(db, "SELECT name FROM pragma_table_info('chat_events')", [])?
			if !chat_columns.contains("source_chat_event_id") {
				execute!(db, "ALTER TABLE chat_events ADD COLUMN source_chat_event_id INTEGER REFERENCES chat_events(id)", [])?
			}
			if !chat_columns.contains("parent_id") {
				execute!(db, "ALTER TABLE chat_events ADD COLUMN parent_id INTEGER REFERENCES chat_events(id)", [])?
			}
			worker_columns = query!(db, "SELECT name FROM pragma_table_info('worker_session_events')", [])?
			if !worker_columns.contains("tool_call_event_id") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN tool_call_event_id INTEGER REFERENCES worker_session_events(event_id)", [])?
			}
			if !worker_columns.contains("run_identity") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN run_identity TEXT", [])?
			}
			if !worker_columns.contains("run_cleaned_at") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN run_cleaned_at TEXT", [])?
			}
			if !worker_columns.contains("parent_id") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN parent_id INTEGER REFERENCES worker_session_events(event_id)", [])?
			}
			if !worker_columns.contains("source_router_event_id") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN source_router_event_id INTEGER REFERENCES chat_events(id)", [])?
			}
			migrate_input_parents!(db, worker_columns)?
			migrate_timestamps!(db)?
			Sqlite.exec!(db, backfill_audit_links).map_err(|error| DatabaseFailed(error))?
			Sqlite.exec!(db, event_indexes).map_err(|error| DatabaseFailed(error))
		},
	)?
	Sqlite.exec!(db, "PRAGMA foreign_keys = ON").map_err(|error| DatabaseFailed(error))
}

migrate_timestamps! : Sqlite.Connection => Try({}, Storage.Error)
migrate_timestamps! = |db| {
	# Use one migration time for all unknown dates, without overwriting recorded ones.
	migrated_at = insert_id!(db, "SELECT ${utc_now_sql}", [])?
	require_timestamp!(db, "worker_sessions", "created_at", migrated_at)?
	require_timestamp!(db, "worker_sessions", "updated_at", migrated_at)?
	require_timestamp!(db, "worker_session_events", "created_at", migrated_at)?
	require_timestamp!(db, "chat_events", "created_at", migrated_at)
}

require_timestamp! : Sqlite.Connection, Str, Str, Str => Try({}, Storage.Error)
require_timestamp! = |db, table, column, migrated_at| {
	match query!(db, "SELECT \"notnull\" FROM pragma_table_info(?1) WHERE name = ?2", [table, column])? {
		["1"] => return Ok({})
		["0"] => {}
		[] => execute!(db, "ALTER TABLE ${table} ADD COLUMN ${column} TEXT", [])?
		_ => return Err(InvalidMigration)
	}
	execute!(db, "UPDATE ${table} SET ${column} = ?1 WHERE ${column} IS NULL", [migrated_at])?
	execute!(db, "ALTER TABLE ${table} ALTER COLUMN ${column} SET NOT NULL", [])
}

migrate_input_parents! : Sqlite.Connection, List(Str) => Try({}, Storage.Error)
migrate_input_parents! = |db, columns| {
	has_queue_flag = columns.contains("enqueued")
	has_target = columns.contains("target_turn_id")
	if has_queue_flag or has_target or !columns.contains("parent_id") {
		pending = if has_queue_flag {
			"enqueued = 1"
		} else {
			"turn_id IS NULL"
		}
		# Anchor consumed legacy inputs to their known turn, not a guessed predecessor.
		execute!(db, "UPDATE worker_session_events SET parent_id = turn_id WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NOT NULL AND NOT (${pending})", [])?
		if has_target {
			execute!(db, "UPDATE worker_session_events SET turn_id = target_turn_id WHERE kind = 'message_received' AND (${pending}) AND target_turn_id IS NOT NULL", [])?
		}
		execute!(db, "DROP INDEX IF EXISTS worker_pending_corrections", [])?
		if has_queue_flag {
			execute!(db, "ALTER TABLE worker_session_events DROP COLUMN enqueued", [])?
		}
		if has_target {
			execute!(db, "ALTER TABLE worker_session_events DROP COLUMN target_turn_id", [])?
		}
	}
	Ok({})
}

backfill_audit_links : Str
backfill_audit_links = Str.join_with(
	[
		"UPDATE chat_events AS event",
		"SET parent_id = (SELECT max(previous.id) FROM chat_events AS previous WHERE previous.id < event.id)",
		"WHERE event.parent_id IS NULL AND event.id > (SELECT min(id) FROM chat_events);",
		# Routing could finish out of order. Without an explicit source on the reply, chat order can't identify it.
		"WITH router_replies AS (",
		"  SELECT source_chat_event_id, min(id) AS id FROM chat_events",
		"  WHERE role = 'assistant' AND worker_outcome_event_id IS NULL AND source_chat_event_id IS NOT NULL",
		"  GROUP BY source_chat_event_id HAVING count(*) = 1)",
		"UPDATE worker_session_events AS input SET source_router_event_id = reply.id",
		"FROM router_replies AS reply",
		"WHERE input.kind = 'message_received' AND input.source_router_event_id IS NULL",
		"  AND input.source_chat_event_id = reply.source_chat_event_id;",
	],
	"\n",
)

check_references! : Sqlite.Connection => Try({}, Storage.Error)
check_references! = |db| {
	violations = query!(db, "SELECT 'violation' FROM pragma_foreign_key_check LIMIT 1", [])?
	if violations.is_empty() {
		Ok({})
	} else {
		Err(InvalidMigration)
	}
}

migrate_outcomes : Str
migrate_outcomes = Str.join_with(
	[
		"INSERT INTO worker_session_events (session_id, kind, turn_id, content)",
		"  SELECT turn.session_id, 'turn_finished', outcome.turn_id, outcome.answer",
		"  FROM worker_outcomes AS outcome JOIN worker_turns AS turn ON turn.id = outcome.turn_id ORDER BY outcome.id;",
		chat_table_sql("chat_events_next"),
		"INSERT INTO chat_events_next (id, role, content, worker_outcome_event_id)",
		"  SELECT chat.id, chat.role, chat.content, event.event_id FROM chat_events AS chat",
		"  LEFT JOIN worker_outcomes AS outcome ON outcome.id = chat.worker_outcome_id",
		"  LEFT JOIN worker_session_events AS event ON event.turn_id = outcome.turn_id AND event.kind = 'turn_finished';",
		"DROP TABLE chat_events;",
		"ALTER TABLE chat_events_next RENAME TO chat_events;",
		"DROP TABLE worker_outcomes;",
	],
	"\n",
)

chat_table_sql : Str -> Str
chat_table_sql = |table| "CREATE TABLE IF NOT EXISTS ${table} (id INTEGER PRIMARY KEY, role TEXT NOT NULL, content TEXT NOT NULL, worker_outcome_event_id INTEGER UNIQUE REFERENCES worker_session_events(event_id), routed INTEGER NOT NULL DEFAULT 0 CHECK (routed IN (0, 1))) STRICT;"

LegacyEvent : { type ?: Str, role ?: Str, content ?: Str, output ?: Str, name ?: Str, call_id ?: Str, arguments ?: Str }

migrate_event_columns! : Sqlite.Connection => Try({}, Storage.Error)
migrate_event_columns! = |db| {
	for definition in ["kind TEXT NOT NULL DEFAULT 'user'", "content TEXT", "tool TEXT", "call_id TEXT", "arguments TEXT"] {
		Sqlite.exec!(db, "ALTER TABLE worker_session_events ADD COLUMN ${definition}").map_err(|error| DatabaseFailed(error))?
	}
	rows = query_rows!(
		db,
		"SELECT event_id, payload FROM worker_session_events",
		[],
		|statement| {
			id = column!(statement, 0)?
			payload = column!(statement, 1)?
			Ok({ id, payload })
		},
	)?
	for { id, payload } in rows {
		parsed : Try(LegacyEvent, _)
		parsed = Json.parse(payload)
		event = parsed.map_err(|_| InvalidMigration)?
		match event.?type {
			Ok("tool_call") => {
				tool = event.?name.map_err(|_| InvalidMigration)?
				call_id = event.?call_id.map_err(|_| InvalidMigration)?
				arguments = event.?arguments.map_err(|_| InvalidMigration)?
				execute!(db, "UPDATE worker_session_events SET kind = 'tool_call', tool = ?2, call_id = ?3, arguments = ?4 WHERE event_id = ?1", [id, tool, call_id, arguments])?
			}
			Ok("tool_result") => {
				tool = event.?name.map_err(|_| InvalidMigration)?
				call_id = event.?call_id.map_err(|_| InvalidMigration)?
				content = event.?output.map_err(|_| InvalidMigration)?
				execute!(db, "UPDATE worker_session_events SET kind = 'tool_result', tool = ?2, call_id = ?3, content = ?4 WHERE event_id = ?1", [id, tool, call_id, content])?
			}
			kind_result => {
				kind = match kind_result {
					Ok("message_received") => "message_received"
					Err(_) => event.?role.map_err(|_| InvalidMigration)?
					_ => return Err(InvalidMigration)
				}
				content = event.?content.map_err(|_| InvalidMigration)?
				execute!(db, "UPDATE worker_session_events SET kind = ?2, content = ?3 WHERE event_id = ?1", [id, kind, content])?
			}
		}
	}
	Sqlite.exec!(db, "ALTER TABLE worker_session_events DROP COLUMN payload").map_err(|error| DatabaseFailed(error))
}

migrate_turns : Str
migrate_turns = Str.join_with(
	[
		event_table_sql("worker_session_events_next"),
		"INSERT INTO worker_session_events_next (event_id, session_id, kind, content, tool, call_id, arguments, source_chat_event_id, turn_id)",
		"  SELECT event.event_id, event.session_id, event.kind, event.content, event.tool, event.call_id, event.arguments, event.source_chat_event_id, coalesce(consumed.turn_id, event.turn_id)",
		"  FROM worker_session_events AS event LEFT JOIN worker_turn_inputs AS consumed ON consumed.input_event_id = event.event_id;",
		# Temporarily keep the old turn ID on each new start event to remap its links.
		"INSERT INTO worker_session_events_next (session_id, kind, turn_id) SELECT session_id, 'turn_started', id FROM worker_turns ORDER BY id;",
		"UPDATE worker_session_events_next AS event SET turn_id = started.event_id FROM worker_session_events_next AS started",
		"  WHERE event.kind != 'turn_started' AND started.kind = 'turn_started' AND event.turn_id = started.turn_id;",
		"UPDATE worker_session_events_next SET turn_id = NULL WHERE kind = 'turn_started';",
		"DROP TABLE worker_turn_inputs;",
		"DROP TABLE worker_session_events;",
		"ALTER TABLE worker_session_events_next RENAME TO worker_session_events;",
		"DROP TABLE worker_turns;",
	],
	"\n",
)

event_table_sql : Str -> Str
event_table_sql = |table| Str.join_with(
	[
		"CREATE TABLE IF NOT EXISTS ${table} (",
		"  event_id INTEGER PRIMARY KEY,",
		"  session_id TEXT NOT NULL REFERENCES worker_sessions(id),",
		"  kind TEXT NOT NULL, content TEXT, tool TEXT, call_id TEXT, arguments TEXT,",
		"  source_chat_event_id INTEGER REFERENCES chat_events(id),",
		"  turn_id INTEGER REFERENCES worker_session_events(event_id)",
		") STRICT;",
	],
	"\n",
)

event_indexes : Str
event_indexes = Str.join_with(
	[
		"CREATE INDEX IF NOT EXISTS pending_run_cleanup ON worker_session_events(event_id) WHERE run_identity IS NOT NULL AND run_cleaned_at IS NULL;",
		"CREATE INDEX IF NOT EXISTS session_event_order ON worker_session_events(session_id, event_id);",
		"CREATE INDEX IF NOT EXISTS worker_pending_corrections ON worker_session_events(session_id, turn_id, event_id) WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NOT NULL;",
		"CREATE INDEX IF NOT EXISTS worker_event_parent ON worker_session_events(parent_id) WHERE parent_id IS NOT NULL;",
		"CREATE INDEX IF NOT EXISTS worker_turn_events ON worker_session_events(turn_id) WHERE turn_id IS NOT NULL;",
		"CREATE UNIQUE INDEX IF NOT EXISTS worker_terminal_event ON worker_session_events(turn_id) WHERE kind = 'turn_finished';",
	],
	"\n",
)

schema : Str
schema = Str.join_with(
	[
		"CREATE TABLE IF NOT EXISTS worker_sessions (id TEXT PRIMARY KEY NOT NULL) STRICT;",
		event_table_sql("worker_session_events"),
		"CREATE TABLE IF NOT EXISTS worker_codemode_v1 (turn_id INTEGER PRIMARY KEY REFERENCES worker_session_events(event_id), state TEXT NOT NULL) STRICT;",
		chat_table_sql("chat_events"),
	],
	"\n",
)

# BEGIN may yield while waiting for a writer lock. Once it succeeds, the body must use only non-yielding SQLite effects.
transaction! : Sqlite.Connection, (() => Try(a, Storage.Error)) => Try(a, Storage.Error)
transaction! = |db, action!| {
	Sqlite.begin_immediate!(db).map_err(|error| DatabaseFailed(error))?
	result = match action!() {
		Ok(value) => match Sqlite.exec!(db, "COMMIT") {
			Ok({}) => Ok(value)
			Err(error) => Err(DatabaseFailed(error))
		}
		Err(error) => Err(error)
	}
	match result {
		Ok(value) => Ok(value)
		Err(error) => {
			Sqlite.exec!(db, "ROLLBACK").map_err(|rollback| DatabaseFailed(rollback))?
			Err(error)
		}
	}
}

with_statement! : Sqlite.Connection, Str, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(a, Storage.Error)
with_statement! = |db, sql, params, action!| {
	statement = Sqlite.prepare!(db, sql).map_err(|error| DatabaseFailed(error))?
	result = use_statement!(statement, params, action!)
	finalized = Sqlite.finalize!(statement)
	match result {
		Ok(value) => {
			finalized.map_err(|error| DatabaseFailed(error))?
			Ok(value)
		}
		Err(error) => Err(error)
	}
}

use_statement! : Sqlite.Statement, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(a, Storage.Error)
use_statement! = |statement, params, action!| {
	var $index = 1
	for param in params {
		Sqlite.bind_text!(statement, $index, param).map_err(|error| DatabaseFailed(error))?
		$index = $index + 1
	}
	action!(statement)
}

execute! : Sqlite.Connection, Str, List(Str) => Try({}, Storage.Error)
execute! = |db, sql, params| with_statement!(
	db,
	sql,
	params,
	|statement| {
		step = Sqlite.step!(statement).map_err(|error| DatabaseFailed(error))?
		match step {
			Done => Ok({})
			Row => Err(UnexpectedRow)
		}
	},
)

query! : Sqlite.Connection, Str, List(Str) => Try(List(Str), Storage.Error)
query! = |db, sql, params| query_rows!(db, sql, params, |statement| column!(statement, 0))

query_rows! : Sqlite.Connection, Str, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(List(a), Storage.Error)
query_rows! = |db, sql, params, read_row!| with_statement!(db, sql, params, |statement| rows!(statement, read_row!, []))

column! : Sqlite.Statement, I32 => Try(Str, Storage.Error)
column! = |statement, index| Sqlite.column_text!(statement, index).map_err(|error| DatabaseFailed(error))

insert_id! : Sqlite.Connection, Str, List(Str) => Try(Str, Storage.Error)
insert_id! = |db, sql, params| match query!(db, sql, params)? {
	[id] => Ok(id)
	_ => Err(UnexpectedRow)
}

rows! : Sqlite.Statement, (Sqlite.Statement => Try(a, Storage.Error)), List(a) => Try(List(a), Storage.Error)
rows! = |statement, read_row!, rows| {
	step = Sqlite.step!(statement).map_err(|error| DatabaseFailed(error))?
	match step {
		Done => Ok(rows)
		Row => {
			row = read_row!(statement)?
			rows!(statement, read_row!, rows.append(row))
		}
	}
}

require_session! : Sqlite.Connection, Str => Try({}, Storage.Error)
require_session! = |db, id| {
	matches = query!(db, "SELECT id FROM worker_sessions WHERE id = ?1", [id])?
	if matches.is_empty() {
		Err(NotFound)
	} else {
		Ok({})
	}
}
