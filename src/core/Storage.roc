import pf.Sqlite
import Migrations
import MigrationRegistry

Storage := { db : Sqlite.Connection, directory : Str }.{
	sessions_directory : Storage -> Str
	sessions_directory = |Storage.{ directory, .. }| directory

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, EmptyInstruction, NotFound, SourceNotFound, InputUnavailable, UnexpectedRow, UnknownEvent(Str), MigrationFailed(Str)]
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

	close! = |Storage.{ db, .. }| Sqlite.close!(db).map_err(connection_error)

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
	router_log! : Storage, Str => Try(List(RouterEvent), Error)
	router_log! = |Storage.{ db, .. }, source| query_rows!(
		db,
		"SELECT router_turn_kind, content FROM chat_events WHERE source_chat_event_id=?1 AND role='model' ORDER BY id",
		[source],
		|stmt| {
			match column!(stmt, 0)? {
				"model_response" => Ok(ModelResponse(column!(stmt, 1)?))
				"tool_result" => Ok(ToolResult(column!(stmt, 1)?))
				"inbox" => Ok(Inbox(column!(stmt, 1)?))
				kind => Err(UnknownEvent(kind))
			}
		},
	)

	consume_router_messages! : Storage, Str => Try(List(Message), Error)
	consume_router_messages! = |Storage.{ db, .. }, source| transaction!(
		db,
		|| {
			pending = query_rows!(db, router_inbox_sql, [source], read_route!)?
			messages = pending.map(|entry| entry.message)
			if !pending.is_empty() {
				for entry in pending {
					execute!(db, "UPDATE chat_events SET routed=1, source_chat_event_id=?1, router_turn_kind=CASE WHEN role='user' THEN 'message_received' ELSE router_turn_kind END WHERE id=?2", [source, entry.id])?
				}
				# A message may arrive during a tool call. Replay it where it was consumed, after the result.
				append_router_event!(db, source, "inbox", Json.to_str(messages))?
			}
			Ok(messages)
		},
	)

	accept_router_block! : Storage, Str, Str, List(TurnEvent) => Try(BlockResult, Error)
	accept_router_block! = |Storage.{ db, .. }, source, response, events| transaction!(
		db,
		|| {
			if router_has_messages!(db, source)? {
				Ok(Superseded)
			} else {
				append_router_event!(db, source, "model_response", response)?
				Ok(Accepted(events))
			}
		},
	)

	finish_router_call! = |Storage.{ db, .. }, source, call_id, output| append_router_event!(db, source, "tool_result", Json.to_str({ call_id, output }))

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

	route_pending! = |Storage.{ db, .. }, source| {
		pending = query!(db, "SELECT id FROM chat_events WHERE id=?1 AND role IN ('user','worker') AND routed=0", [source])?
		Ok(!pending.is_empty())
	}

	next_route! : Storage => Try(List({ id : Str, message : Message }), Error)
	next_route! = |Storage.{ db, .. }| query_rows!(db, "SELECT id, role, content FROM chat_events WHERE role IN ('user','worker') AND routed=0 ORDER BY id LIMIT 1", [], read_route!)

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

	try_finish_route! : Storage, Str, Str => Try(Bool, Error)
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
	BlockResult : [Accepted(List(TurnEvent)), Superseded]
	accept_block! : Storage, Str, Str, List(BlockItem) => Try(BlockResult, Error)
	accept_block! = |Storage.{ db, .. }, session, turn, items| {
		transaction!(
			db,
			|| {
				if !query!(db, "${pending_messages_sql} LIMIT 1", [session, turn])?.is_empty() {
					return Ok(Superseded)
				}
				var $events = []
				for item in items {
					event = match item {
						Assistant(text) => {
							append_text!(db, session, turn, "assistant", text)?
							Assistant(text)
						}
						Answer(text) => {
							append_text!(db, session, turn, "answer", text)?
							Answer(text)
						}
						Reasoning(text) => {
							append_text!(db, session, turn, "reasoning", text)?
							Reasoning(text)
						}
						Call(call) => Call(insert_call!(db, session, turn, call)?, call)
					}
					$events = $events.append(event)
				}
				Ok(Accepted($events))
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
		MigrationFailed(detail) => detail
		InvalidConnection => "Invalid SQLite connection"
		InvalidStatement => "Invalid SQLite statement"
		DatabaseFailed({ code, detail }) => "SQLite ${Str.inspect(code)}: ${detail}"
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
		"  '', CASE WHEN router_turn_kind='turn_started' THEN id ELSE coalesce(source_chat_event_id, '') END, coalesce(source_chat_event_id, ''), coalesce(worker_outcome_event_id, ''), '', '', '', created_at, ''",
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

# Older databases can have several interrupted routes. Never absorb a source with its own log.
router_inbox_sql : Str
router_inbox_sql = Str.join_with(
	[
		"SELECT c.id, c.role, c.content FROM chat_events c",
		"WHERE c.id > ?1 AND c.role IN ('user','worker') AND c.routed=0",
		"AND NOT EXISTS (SELECT 1 FROM chat_events e WHERE e.source_chat_event_id=c.id AND e.role='model')",
		"ORDER BY c.id",
	],
	"\n",
)

read_route! = |stmt| {
	id = column!(stmt, 0)?
	role = column!(stmt, 1)?
	content = column!(stmt, 2)?
	Ok({ id, message: { role, content } })
}

router_has_messages! = |db, source| {
	pending = query!(db, "${router_inbox_sql} LIMIT 1", [source])?
	Ok(!pending.is_empty())
}

append_router_event! = |db, source, kind, content| execute!(db, "INSERT INTO chat_events(role, content, source_chat_event_id, router_turn_kind, created_at) VALUES ('model', ?1, ?2, ?3, ${utc_now_sql})", [content, source, kind])

finish_route! = |db, source, reply| {
	match query!(db, "SELECT routed FROM chat_events WHERE id=?1 AND role IN ('user','worker')", [source])? {
		["1"] => return Ok({})
		["0"] => {}
		_ => return Err(SourceNotFound)
	}
	execute!(db, "INSERT INTO chat_events (role, content, source_chat_event_id, router_turn_kind, created_at) VALUES ('assistant', ?1, ?2, 'turn_finished', ${utc_now_sql})", [reply, source])?
	execute!(db, "UPDATE chat_events SET routed = 1 WHERE id = ?1", [source])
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

initialize! : Sqlite.Connection, Migrations.Target => Try({}, Storage.Error)
initialize! = |db, target| {
	ledger = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name = 'schema_migrations'", [])?
	applied = if !ledger.is_empty() {
		rows = query_rows!(
			db,
			"SELECT number, name FROM schema_migrations ORDER BY number",
			[],
			|stmt| {
				number = column!(stmt, 0)?
				name = column!(stmt, 1)?
				Ok({ number, name })
			},
		)?
		if rows.is_empty() {
			return Err(MigrationFailed("Migration ledger is missing its baseline"))
		}
		rows
	} else if query!(db, "SELECT name FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*' LIMIT 1", [])?.is_empty() {
		[]
	} else {
		return Err(MigrationFailed("Unsupported unversioned database. Stop the server, move the entire sessions directory aside, and start with a fresh directory."))
	}
	changes = Migrations.plan(MigrationRegistry.entries, applied, target).map_err(|why| MigrationFailed(why))?
	Sqlite.enable_wal!(db).map_err(connection_error)?
	exec!(db, "PRAGMA foreign_keys = ON")?
	for change in changes {
		rebuild = match change.action {
			Rebuild(_) => True
			_ => False
		}
		if rebuild {
			exec!(db, "PRAGMA foreign_keys = OFF")?
		}
		transaction!(db, || apply_change!(db, change)).map_err(|error| MigrationFailed("Migration ${Str.inspect(change.number)} ${change.name} (${Str.inspect(change.direction)}): ${Storage.error_message(error)}"))?
		if rebuild {
			exec!(db, "PRAGMA foreign_keys = ON")?
		}
	}
	Ok({})
}

apply_change! : Sqlite.Connection, Migrations.Change => Try({}, Storage.Error)
apply_change! = |db, change| {
	result = match change.action {
		Sql(sql) | Rebuild(sql) => Sqlite.exec!(db, sql)
		Run(run!) => run!(db)
	}
	result.map_err(connection_error)?
	params = [Str.inspect(change.number), change.name]
	match change.direction {
		Up => execute!(db, "INSERT INTO schema_migrations (number, name) VALUES (?1, ?2)", params)?
		Down => execute!(db, "DELETE FROM schema_migrations WHERE number = ?1 AND name = ?2", params)?
	}
	violations = query!(db, "PRAGMA foreign_key_check", [])?
	if violations.is_empty() {
		Ok({})
	} else {
		Err(MigrationFailed("Foreign key check failed for ${violations.first() ?? ""}"))
	}
}

connection_error : Sqlite.ConnectionError -> Storage.Error
connection_error = |error| match error {
	InvalidConnection => InvalidConnection
	SqliteError(info) => DatabaseFailed(info)
}

statement_error : Sqlite.StatementError -> Storage.Error
statement_error = |error| match error {
	InvalidStatement => InvalidStatement
	SqliteError(info) => DatabaseFailed(info)
}

exec! : Sqlite.Connection, Str => Try({}, Storage.Error)
exec! = |db, sql| Sqlite.exec!(db, sql).map_err(connection_error)

# BEGIN may yield while waiting for a writer lock. Once it succeeds, the body must use only non-yielding SQLite effects.
transaction! : Sqlite.Connection, (() => Try(a, Storage.Error)) => Try(a, Storage.Error)
transaction! = |db, action!| {
	Sqlite.begin_immediate!(db).map_err(connection_error)?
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

with_statement! : Sqlite.Connection, Str, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(a, Storage.Error)
with_statement! = |db, sql, params, action!| {
	statement = Sqlite.prepare!(db, sql).map_err(connection_error)?
	result = use_statement!(statement, params, action!)
	finalized = Sqlite.finalize!(statement)
	match result {
		Ok(value) => {
			finalized.map_err(statement_error)?
			Ok(value)
		}
		Err(error) => Err(error)
	}
}

use_statement! : Sqlite.Statement, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(a, Storage.Error)
use_statement! = |statement, params, action!| {
	var $index = 1
	for param in params {
		Sqlite.bind_text!(statement, $index, param).map_err(statement_error)?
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
		step = Sqlite.step!(statement).map_err(statement_error)?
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
column! = |statement, index| Sqlite.column_text!(statement, index).map_err(statement_error)

insert_id! : Sqlite.Connection, Str, List(Str) => Try(Str, Storage.Error)
insert_id! = |db, sql, params| match query!(db, sql, params)? {
	[id] => Ok(id)
	_ => Err(UnexpectedRow)
}

rows! : Sqlite.Statement, (Sqlite.Statement => Try(a, Storage.Error)), List(a) => Try(List(a), Storage.Error)
rows! = |statement, read_row!, rows| {
	step = Sqlite.step!(statement).map_err(statement_error)?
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
