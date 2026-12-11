import pf.Sqlite

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Error), EmptyInstruction, NotFound, SourceNotFound, InputUnavailable, UnexpectedRow, UnknownEvent(Str), InvalidMigration]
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
		worker_outcome_event_id : Str,
		tool_call_event_id : Str,
		tool : Str,
		call_id : Str,
		arguments : Str,
		created_at : Str,
	}
	ChatMessage : { role : Str, content : Str, session_id ?: Str }
	Candidate : { id : Str, title : Str, summary : Str, opening : Str, latest_outcome : Str, active_instruction : Str }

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

	RouterEvent : [ModelResponse(Str), ToolResult(Str)]
	router_log! : Storage, Str => Try(List(RouterEvent), Error)
	router_log! = |Storage.{ db, .. }, source| query_rows!(
		db,
		"SELECT router_turn_kind, content FROM chat_events WHERE source_chat_event_id=?1 AND role='model' ORDER BY id",
		[source],
		|stmt| {
			match column!(stmt, 0)? {
				"model_response" => Ok(ModelResponse(column!(stmt, 1)?))
				"tool_result" => Ok(ToolResult(column!(stmt, 1)?))
				kind => Err(UnknownEvent(kind))
			}
		},
	)

	append_router_event! : Storage, Str, RouterEvent => Try({}, Error)
	append_router_event! = |Storage.{ db, .. }, source, event| {
		(kind, content) = match event {
			ModelResponse(text) => ("model_response", text)
			ToolResult(text) => ("tool_result", text)
		}
		execute!(db, "INSERT INTO chat_events(role, content, source_chat_event_id, router_turn_kind, created_at) VALUES ('model', ?1, ?2, ?3, ${utc_now_sql})", [content, source, kind])
	}

	QueuedInput : { session_id : Str, event_id : Str }
	ClaimedInput : { turn_id : Str, text : Str }

	append_user_message! : Storage, Str => Try(Str, Error)
	append_user_message! = |Storage.{ db, .. }, message| transaction!(db, || insert_user_message!(db, message))

	append_session_message! : Storage, Str, Str => Try(Str, Error)
	append_session_message! = |Storage.{ db, .. }, session, message| transaction!(
		db,
		|| {
			source = insert_id!(db, "INSERT INTO chat_events (role, content, routed, created_at) VALUES ('user', ?1, 1, ${utc_now_sql}) RETURNING CAST(id AS TEXT)", [message])?
			_ = insert_input!(db, session, message, source)?
			Ok(source)
		},
	)

	queue_summary! = |Storage.{ db, .. }, session_id, summary| {
		if summary.trim().is_empty() {
			return Err(EmptyInstruction)
		}
		insert_id!(db, "INSERT INTO chat_events (role, content, router_turn_kind, created_at) VALUES ('worker', ?1, 'worker_summary', ${utc_now_sql}) RETURNING CAST(id AS TEXT)", [Json.to_str({ session_id: session_id, summary: summary })])
	}

	recoverable_sources! = |Storage.{ db, .. }| query!(db, "SELECT id FROM chat_events WHERE role IN ('user','worker') AND routed = 0 UNION SELECT source_chat_event_id FROM worker_session_events WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL AND source_chat_event_id IS NOT NULL ORDER BY 1", [])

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

	unrouted_content! = |Storage.{ db, .. }, source| query_rows!(
		db,
		"SELECT role, content FROM chat_events WHERE role IN ('user','worker') AND routed=0 AND id=?1",
		[source],
		|stmt| {
			role = column!(stmt, 0)?
			content = column!(stmt, 1)?
			Ok({ role, content })
		},
	)

	source_inputs! : Storage, Str => Try(List(QueuedInput), Error)
	source_inputs! = |Storage.{ db, .. }, source| query_rows!(
		db,
		"SELECT session_id, event_id FROM worker_session_events WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL AND source_chat_event_id = ?1 ORDER BY event_id",
		[source],
		|statement| {
			session_id = column!(statement, 0)?
			event_id = column!(statement, 1)?
			Ok({ session_id, event_id })
		},
	)

	create_worker! = |Storage.{ db, .. }, source, session, text| transaction!(
		db,
		|| {
			execute!(db, "INSERT INTO worker_sessions (id, created_at, updated_at) VALUES (?1, ${utc_now_sql}, ${utc_now_sql})", [session])?
			insert_input!(db, session, text, source)
		},
	)

	send_input! = |Storage.{ db, .. }, source, session, text| transaction!(db, || insert_input!(db, session, text, source))

	finish_route! = |Storage.{ db, .. }, source, reply| transaction!(
		db,
		|| {
			match query!(db, "SELECT routed FROM chat_events WHERE id=?1 AND role IN ('user','worker')", [source])? {
				["1"] => return Ok({})
				["0"] => {}
				_ => return Err(SourceNotFound)
			}
			execute!(db, "INSERT INTO chat_events (role, content, source_chat_event_id, router_turn_kind, created_at) VALUES ('assistant', ?1, ?2, 'turn_finished', ${utc_now_sql})", [reply, source])?
			execute!(db, "UPDATE chat_events SET routed = 1 WHERE id = ?1", [source])
		},
	)

	next_runnable_input! = |Storage.{ db, .. }, session| query!(db, "${open_turns_sql} SELECT event_id FROM worker_session_events WHERE session_id=?1 AND kind='message_received' AND parent_id IS NULL AND turn_id IS NULL AND NOT EXISTS (SELECT 1 FROM open_turns WHERE session_id=?1) ORDER BY event_id LIMIT 1", [session])

	claim_input! : Storage, QueuedInput => Try(ClaimedInput, Error)
	claim_input! = |Storage.{ db, .. }, input| transaction!(db, || claim_in_turn!(db, input))

	opening_for_turn! = |Storage.{ db, .. }, session, turn| insert_id!(db, "SELECT content FROM worker_session_events WHERE session_id=?1 AND turn_id=?2 AND parent_id=?2 AND kind='message_received' ORDER BY event_id LIMIT 1", [session, turn])

	ToolCall : { name : Str, call_id : Str, arguments : Str }
	PendingCall : { name : Str, call_id : Str, arguments : Str, event_id : Str }
	BlockItem : [Assistant(Str), Answer(Str), Reasoning(Str), Call(ToolCall)]
	TurnEvent : [Message(Str), Assistant(Str), Answer(Str), Reasoning(Str), Call(Str, ToolCall), ToolResult({ call_event_id : Str, output : Str }), Finished(Str)]

	# A message can arrive before the tool result it follows. Replay by parent, not insertion time.
	turn_events! : Storage, Str => Try(List(TurnEvent), Error)
	turn_events! = |Storage.{ db, .. }, turn| query_rows!(
		db,
		"WITH RECURSIVE chain(id, depth) AS (SELECT event_id,0 FROM worker_session_events WHERE event_id=?1 UNION ALL SELECT e.event_id,c.depth+1 FROM chain c JOIN worker_session_events e ON e.parent_id=c.id WHERE e.turn_id=?1) SELECT e.event_id,e.kind,coalesce(e.content,''),coalesce(e.tool,''),coalesce(e.call_id,''),coalesce(e.arguments,''),coalesce(e.tool_call_event_id,'') FROM chain c JOIN worker_session_events e ON e.event_id=c.id WHERE c.depth>0 ORDER BY c.depth,e.event_id",
		[turn],
		|stmt| {
			match column!(stmt, 1)? {
				"message_received" | "user" => Ok(Message(column!(stmt, 2)?))
				"assistant" => Ok(Assistant(column!(stmt, 2)?))
				"answer" => Ok(Answer(column!(stmt, 2)?))
				"turn_finished" => Ok(Finished(column!(stmt, 2)?))
				"reasoning" => Ok(Reasoning(column!(stmt, 2)?))
				"tool_call" => {
					id = column!(stmt, 0)?
					name = column!(stmt, 3)?
					call_id = column!(stmt, 4)?
					arguments = column!(stmt, 5)?
					Ok(Call(id, { name, call_id, arguments }))
				}
				"tool_result" => {
					call_event_id = column!(stmt, 6)?
					output = column!(stmt, 2)?
					Ok(ToolResult({ call_event_id, output }))
				}
				kind => Err(UnknownEvent(kind))
			}
		},
	)

	# Accepting a response and receiving a message compete for the same SQLite writer.
	accept_block! : Storage, Str, Str, List(BlockItem) => Try([Accepted(List(PendingCall)), Superseded], Error)
	accept_block! = |Storage.{ db, .. }, session, turn, items| {
		transaction!(
			db,
			|| {
				if !query!(db, "${pending_messages_sql} LIMIT 1", [session, turn])?.is_empty() {
					return Ok(Superseded)
				}
				var $queue = []
				for item in items {
					match item {
						Assistant(text) => append_text!(db, session, turn, "assistant", text)?
						Answer(text) => append_text!(db, session, turn, "answer", text)?
						Reasoning(text) => append_text!(db, session, turn, "reasoning", text)?
						Call(call) => {
							event_id = insert_call!(db, session, turn, call)?
							$queue = $queue.append({ name: call.name, call_id: call.call_id, arguments: call.arguments, event_id })
						}
					}
				}
				Ok(Accepted($queue))
			},
		)
	}

	finish_call! : Storage, Str, Str, PendingCall, Str => Try({}, Error)
	finish_call! = |Storage.{ db, .. }, session, turn, call, output| {
		event = call.event_id
		transaction!(
			db,
			|| {
				parent = turn_tail!(db, turn)?
				_ = insert_id!(db, "SELECT CAST(event_id AS TEXT) FROM worker_session_events WHERE event_id=?1 AND session_id=?2 AND turn_id=?3 AND kind='tool_call' AND tool=?4 AND call_id=?5", [event, session, turn, call.name, call.call_id])?
				execute!(db, "INSERT INTO worker_session_events (session_id, kind, tool, call_id, content, turn_id, parent_id, tool_call_event_id, created_at) VALUES (?1, 'tool_result', ?2, ?3, ?4, ?5, ?6, ?7, ${utc_now_sql})", [session, call.name, call.call_id, output, turn, parent, event])
			},
		)
	}

	consume_messages! = |Storage.{ db, .. }, session, turn| {
		if query!(db, "${pending_messages_sql} LIMIT 1", [session, turn])?.is_empty() {
			return Ok([])
		}
		transaction!(db, || take_pending_messages!(db, session, turn))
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

	try_finish_turn! : Storage, Str, Str, Str => Try(Bool, Error)
	try_finish_turn! = |Storage.{ db, .. }, session, turn, answer| transaction!(
		db,
		|| {
			pending = query!(db, "${pending_messages_sql} LIMIT 1", [session, turn])?
			if pending.is_empty() {
				if !answer.is_empty() {
					append_text!(db, session, turn, "assistant", answer)?
				}
				finish_worker_turn!(db, turn, answer)?
				Ok(True)
			} else {
				Ok(False)
			}
		},
	)

	fail_worker_turn! = |Storage.{ db, .. }, turn, detail| transaction!(db, || finish_worker_turn!(db, turn, detail))

	prior_messages! : Storage, Str, Str => Try(List(Message), Error)
	prior_messages! = |Storage.{ db, .. }, id, turn| {
		require_session!(db, id)?
		query_rows!(
			db,
			"SELECT kind, content FROM worker_session_events WHERE session_id = ?1 AND event_id < CAST(?2 AS INTEGER) AND turn_id IS NOT CAST(?2 AS INTEGER) AND (kind IN ('user', 'assistant') OR (kind = 'message_received' AND parent_id IS NOT NULL AND turn_id IS NOT NULL)) ORDER BY CASE WHEN kind = 'message_received' THEN max(event_id, turn_id) ELSE event_id END, event_id",
			[id, turn],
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

	recent_chat! = |Storage.{ db, .. }, before| query_rows!(db, recent_chat_sql, [before], read_chat!)

	search_sessions! : Storage, Str => Try(List(Candidate), Error)
	search_sessions! = |Storage.{ db, .. }, query| query_rows!(
		db,
		routing_candidates_sql,
		[query.trim()],
		|statement| {
			id = column!(statement, 0)?
			opening = column!(statement, 1)?
			latest_outcome = column!(statement, 2)?
			active_instruction = column!(statement, 3)?
			title = column!(statement, 4)?
			summary = column!(statement, 5)?
			Ok({ id, title, summary, opening, latest_outcome, active_instruction })
		},
	)

	Dialogue : { turn_id : Str, kind : Str, content : Str }
	read_turns! : Storage, Str, U32, U32 => Try(List(Dialogue), Error)
	read_turns! = |Storage.{ db, .. }, id, offset, count| {
		require_session!(db, id)?
		query_rows!(
			db,
			read_turns_sql,
			[id, count.to_str(), offset.to_str()],
			|stmt| {
				turn_id = column!(stmt, 0)?
				kind = column!(stmt, 1)?
				content = column!(stmt, 2)?
				Ok({ turn_id, kind, content })
			},
		)
	}

	error_message : Error -> Str
	error_message = |error| match error {
		EmptyInstruction => "Expected a nonempty instruction"
		NotFound => "Session not found"
		SourceNotFound => "Source chat message not found"
		InputUnavailable => "Worker input is missing or already consumed"
		UnexpectedRow => "Unexpected SQLite row"
		UnknownEvent(kind) => "Unexpected turn event: ${kind}"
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
		"SELECT id, CASE WHEN router_turn_kind IS NOT NULL THEN router_turn_kind WHEN worker_outcome_event_id IS NOT NULL THEN 'worker_update'",
		"  WHEN source_chat_event_id IS NOT NULL THEN 'router_reply' ELSE role END, content,",
		"  '', CASE router_turn_kind WHEN 'turn_started' THEN id WHEN 'turn_finished' THEN source_chat_event_id ELSE '' END, coalesce(source_chat_event_id, ''), coalesce(worker_outcome_event_id, ''), '', '', '', created_at, ''",
		"FROM chat_events WHERE id > ?1 ORDER BY id LIMIT ?2",
	],
	"\n",
)

worker_events_sql : Str
worker_events_sql = Str.join_with(
	[
		"SELECT event_id, kind, coalesce(content, ''), coalesce(parent_id, ''), coalesce(turn_id, ''),",
		"  coalesce(source_chat_event_id, ''), '',",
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
	worker_outcome_event_id = column!(statement, 6)?
	tool = column!(statement, 7)?
	call_id = column!(statement, 8)?
	arguments = column!(statement, 9)?
	created_at = column!(statement, 10)?
	tool_call_event_id = column!(statement, 11)?
	Ok({ id, kind, content, parent_id, turn_id, source_chat_event_id, worker_outcome_event_id, tool_call_event_id, tool, call_id, arguments, created_at })
}

insert_user_message! : Sqlite.Connection, Str => Try(Str, Storage.Error)
insert_user_message! = |db, message| insert_id!(db, "INSERT INTO chat_events (role, content, router_turn_kind, created_at) VALUES ('user', ?1, 'turn_started', ${utc_now_sql}) RETURNING CAST(id AS TEXT)", [message])

insert_input! : Sqlite.Connection, Str, Str, Str => Try(Str, Storage.Error)
insert_input! = |db, session, text, source| {
	if text.trim().is_empty() {
		return Err(EmptyInstruction)
	}
	active = query!(db, "SELECT id FROM worker_sessions WHERE id = ?1 AND deleted_at IS NULL", [session])?
	if active.is_empty() {
		return Err(NotFound)
	}
	insert_id!(db, "INSERT INTO worker_session_events (session_id, kind, content, source_chat_event_id, created_at) VALUES (?1, 'message_received', ?2, ?3, ${utc_now_sql}) RETURNING CAST(event_id AS TEXT)", [session, text, source])
}

pending_messages_sql : Str
pending_messages_sql = "SELECT event_id FROM worker_session_events WHERE session_id=?1 AND (turn_id IS NULL OR turn_id=?2) AND kind='message_received' AND parent_id IS NULL ORDER BY event_id"

take_pending_messages! = |db, session, turn| {
	ids = query!(db, pending_messages_sql, [session, turn])?
	var $parent = turn_tail!(db, turn)?
	var $texts = []
	for id in ids {
		text = insert_id!(db, "UPDATE worker_session_events SET parent_id=?2, turn_id=?3 WHERE event_id=?1 RETURNING content", [id, $parent, turn])?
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

append_text! = |db, id, turn, kind, content| {
	parent = turn_tail!(db, turn)?
	execute!(db, "INSERT INTO worker_session_events (session_id, kind, content, turn_id, parent_id, created_at) VALUES (?1, ?5, ?2, ?3, ?4, ${utc_now_sql})", [id, content, turn, parent, kind])
}

finish_worker_turn! = |db, turn, answer| {
	parent = turn_tail!(db, turn)?
	execute!(db, "INSERT INTO worker_session_events (session_id, kind, turn_id, content, parent_id, created_at) SELECT session_id, 'turn_finished', event_id, ?2, ?3, ${utc_now_sql} FROM worker_session_events WHERE event_id = ?1 AND kind = 'turn_started'", [turn, answer, parent])
}

claim_in_turn! : Sqlite.Connection, Storage.QueuedInput => Try(Storage.ClaimedInput, Storage.Error)
claim_in_turn! = |db, { session_id, event_id }| {
	open = query!(db, "${open_turns_sql} SELECT 1 FROM open_turns WHERE session_id=?1 LIMIT 1", [session_id])?
	if !open.is_empty() {
		return Err(InputUnavailable)
	}
	turn_id = insert_id!(db, "INSERT INTO worker_session_events (session_id, kind, created_at) SELECT session_id, 'turn_started', ${utc_now_sql} FROM worker_session_events WHERE event_id = ?1 AND session_id = ?2 AND kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL RETURNING CAST(event_id AS TEXT)", [event_id, session_id]).map_err(
		|error| match error {
			UnexpectedRow => InputUnavailable
			_ => error
		},
	)?
	text = insert_id!(db, "UPDATE worker_session_events SET turn_id = ?2, parent_id = ?2 WHERE event_id = ?1 RETURNING content", [event_id, turn_id])?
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
		"WITH recent AS (SELECT * FROM chat_events WHERE id < ?1 AND role IN ('user','assistant') ORDER BY id DESC LIMIT 20)",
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

read_turns_sql : Str
read_turns_sql = Str.join_with(
	[
		"WITH turns AS (SELECT event_id FROM worker_session_events WHERE session_id=?1 AND kind='turn_started' ORDER BY event_id LIMIT ?2 OFFSET ?3)",
		"SELECT t.event_id, e.kind, substr(e.content, 1, 1600) FROM turns t JOIN worker_session_events e ON e.turn_id=t.event_id AND e.session_id=?1",
		"WHERE e.kind IN ('message_received','user','assistant','turn_finished') AND e.content IS NOT NULL",
		"ORDER BY t.event_id, e.event_id LIMIT 100",
	],
	"\n",
)

routing_candidates_sql : Str
routing_candidates_sql = Str.join_with(
	[
		open_turns_sql,
		"SELECT session.id, substr(coalesce(first.content, ''), 1, 320),",
		"  substr(coalesce(outcome.content, last.content, ''), 1, 320),",
		"  substr(coalesce(active_input.content, ''), 1, 320),",
		"  substr(coalesce(session.title, session.auto_title), 1, 120), substr(session.summary, 1, 320)",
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
		"  AND event.kind IN ('user', 'message_received')",
		"  ORDER BY event.event_id LIMIT 1)",
		"LEFT JOIN worker_session_events AS last ON outcome.event_id IS NULL AND last.event_id = (",
		"  SELECT event_id FROM worker_session_events WHERE session_id = session.id AND kind = 'assistant'",
		"  ORDER BY event_id DESC LIMIT 1)",
		"WHERE session.deleted_at IS NULL",
		# TODO: Replace these literal substring scans with a full-text search index.
		"AND (?1 = '' OR session.id = ?1 OR instr(lower(coalesce(session.title, session.auto_title)),lower(?1)) OR instr(lower(session.summary),lower(?1))",
		"OR EXISTS (SELECT 1 FROM worker_session_events e WHERE e.session_id=session.id AND e.kind IN ('message_received','user','assistant','turn_finished') AND instr(lower(e.content),lower(?1))))",
		"ORDER BY active.event_id IS NOT NULL DESC, coalesce((SELECT max(event_id) FROM worker_session_events WHERE session_id = session.id), 0) DESC, session.id",
		"LIMIT 20",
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
			if chat_columns.contains("parent_id") {
				execute!(db, "ALTER TABLE chat_events DROP COLUMN parent_id", [])?
			}
			if !chat_columns.contains("router_turn_kind") {
				execute!(db, "ALTER TABLE chat_events ADD COLUMN router_turn_kind TEXT", [])?
				execute!(db, "UPDATE chat_events SET router_turn_kind='turn_finished' WHERE role='assistant' AND source_chat_event_id IS NOT NULL AND worker_outcome_event_id IS NULL", [])?
				execute!(db, "UPDATE chat_events SET router_turn_kind='turn_started' WHERE role='user' AND (routed=0 OR id IN (SELECT source_chat_event_id FROM chat_events WHERE router_turn_kind='turn_finished'))", [])?
			}
			# Older router rows also tagged the JSON payload. Keep interrupted turns replayable.
			execute!(db, "UPDATE chat_events SET content=json_extract(content,'$.Response') WHERE role='model' AND router_turn_kind='model_response' AND json_type(content,'$.Response')='array'", [])?
			execute!(db, "UPDATE chat_events SET content=json_extract(content,'$.Result') WHERE role='model' AND router_turn_kind='tool_result' AND json_type(content,'$.Result')='object'", [])?
			worker_columns = query!(db, "SELECT name FROM pragma_table_info('worker_session_events')", [])?
			if worker_columns.contains("checkpoint_file") {
				execute!(db, "ALTER TABLE worker_session_events DROP COLUMN checkpoint_file", [])?
			}
			execute!(db, "DROP TABLE IF EXISTS worker_codemode_wasm", [])?
			if !worker_columns.contains("tool_call_event_id") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN tool_call_event_id INTEGER REFERENCES worker_session_events(event_id)", [])?
			}
			if !worker_columns.contains("parent_id") {
				execute!(db, "ALTER TABLE worker_session_events ADD COLUMN parent_id INTEGER REFERENCES worker_session_events(event_id)", [])?
			}
			if worker_columns.contains("source_router_event_id") {
				execute!(db, "ALTER TABLE worker_session_events DROP COLUMN source_router_event_id", [])?
			}
			migrate_input_parents!(db, worker_columns)?
			migrate_timestamps!(db)?
			Sqlite.exec!(db, event_indexes).map_err(|error| DatabaseFailed(error))
		},
	)?
	Sqlite.exec!(db, "PRAGMA foreign_keys = ON").map_err(|error| DatabaseFailed(error))?
	Ok({})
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
		"CREATE INDEX IF NOT EXISTS session_event_order ON worker_session_events(session_id, event_id);",
		"DROP INDEX IF EXISTS worker_pending_corrections;",
		"CREATE INDEX IF NOT EXISTS worker_inbox ON worker_session_events(session_id, event_id) WHERE kind='message_received' AND parent_id IS NULL;",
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
