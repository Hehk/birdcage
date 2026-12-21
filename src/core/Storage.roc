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

	Error : [DatabaseFailed(Sqlite.Failure), InvalidConnection, InvalidStatement, NotFound, InputUnavailable, UnexpectedRow, DecodeFailed(Str), UnknownEvent(Str), TurnNotFound(I64), MigrationFailed(Str), CompactionUnavailable, BlankCompactionSummary, InvalidCompactionBoundary(I64)]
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

	EventRow : { event_id : I64, created_at : Str, version : I64, data : Str }
	replay_page! : Storage, I64, I64 => Try(List(EventRow), Error)
	replay_page! = |Storage.{ db, .. }, after_id, page_size| Database.many!(db, Queries.replay_page({ after_id, page_size }))

	rebuild! : Storage => Try({}, Error)
	rebuild! = |Storage.{ db, .. }| transaction!(
		db,
		|| {
			for command in [
				Queries.clear_model_inputs(),
				Queries.clear_context_checkpoints(),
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
				for { event_id, created_at, version, data } in page {
					apply_event!(db, event_id, created_at, decode_event(event_id, version, data)?, True)?
					$after_id = event_id
				}
			}
			Ok({})
		},
	)

	ensure_session! = |Storage.{ db, .. }, initial| transaction!(
		db,
		|| {
			if Database.optional!(db, Queries.session_info({ id: initial.session_id }))? == None {
				_ = append!(db, SessionCreated(initial))?
			}
			Ok({})
		},
	)

	record! : Storage, SessionEvent.Event => Try(I64, Error)
	record! = |Storage.{ db, .. }, event| transaction!(db, || append!(db, event))

	record_pair! : Storage, SessionEvent.Event, (I64 -> SessionEvent.Event) => Try(I64, Error)
	record_pair! = |Storage.{ db, .. }, first, second| transaction!(
		db,
		|| {
			id = append!(db, first)?
			append!(db, second(id))
		},
	)

	turn_input! : Storage, Str, I64 => Try(I64, Error)
	turn_input! = |Storage.{ db, .. }, session, turn| Database.one!(db, Queries.turn_state({ session, turn })).map_ok(|row| row.input_id)

	pending_sessions! : Storage => Try(List(Str), Error)
	pending_sessions! = |Storage.{ db, .. }| Database.many!(db, Queries.pending_sessions()).map_ok(|rows| rows.map(|row| row.id))

	SessionMessage : { id : I64, item : Conversation.Event }

	open_turn! : Storage, Str => Try({ id : I64, input_id : I64, messages : List(SessionMessage), first_turn_id : I64, auto_title : Str, summary : Option(Str), initial_round : U64, input_tokens : Option(I64) }, Error)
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
			checkpoint = checkpoint!(db, session)?
			messages = history!(db, session, checkpoint, None)?
			initial_round = if checkpoint.turn_id == Some(id) {
				{ rounds } = Database.one!(db, Queries.covered_tool_rounds({ turn: Some(id), through_id: checkpoint.after_id }))?
				rounds.to_u64_try().map_err(|_| UnexpectedRow)?
			} else {
				0
			}
			first_turn_id = match work.first_turn_id {
				Some(first) => first
				None => id
			}
			input_tokens = match Database.optional!(db, Queries.model_input({ session: session }))? {
				Some(input) => input.input_tokens
				None => None
			}
			Ok({ id, input_id, messages, first_turn_id, auto_title: work.auto_title, summary: checkpoint.summary, initial_round, input_tokens })
		},
	)

	compaction_input! : Storage, Str, I64 => Try({ through_id : I64, summary : Option(Str), events : List(Conversation.Event) }, Error)
	compaction_input! = |Storage.{ db, .. }, session, turn| transaction!(
		db,
		|| {
			_ = Database.one!(db, Queries.require_live_session({ id: session }))?
			state = turn_state!(db, session, turn)?
			if state.end_id != None {
				return Err(CompactionUnavailable)
			}
			checkpoint = checkpoint!(db, session)?
			input = Database.optional!(db, Queries.model_input({ session: session }))?
			cut = match compaction_cut!(db, session, checkpoint, input)? {
				Some(row) => row
				None => return Err(CompactionUnavailable)
			}
			messages = history!(db, session, checkpoint, Some(cut.through_id))?
			# Defer direct deliveries to the next turn; keep active receipts verbatim too.
			events = messages.keep_if(
				|{ id, item }| match item {
					Message({ role, .. }) => id < cut.input_id or (role != Direct and cut.keep_receipts == 0)
					_ => True
				},
			).map(|row| row.item)
			if events.is_empty() {
				return Err(CompactionUnavailable)
			}
			Ok({ through_id: cut.through_id, summary: checkpoint.summary, events })
		},
	)

	Batch : [Response(Option(I64), List(SessionEvent.Change)), Step(SessionEvent.Change)]

	append_events! : Storage, Str, I64, Batch => Try([Appended(List({ id : I64, event : SessionEvent.Event })), AlreadyClosed], Error)
	append_events! = |Storage.{ db, .. }, session, turn, batch| transaction!(
		db,
		|| {
			state = turn_state!(db, session, turn)?
			if state.end_id != None {
				return Ok(AlreadyClosed)
			}
			changes = match batch {
				Step(change) => [change]
				Response(input_tokens, replies) => {
					# The owner discards replies interrupted by a new receipt. Snapshot before appending any output.
					last = Database.one!(db, Queries.last_visible_input({ session: session }))?
					_ = append!(db, ModelInputAccepted({ session_id: session, turn_id: turn, through_id: last.event_id, input_tokens }))?
					replies
				}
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

	save_initial_metadata! : Storage, Str, (SessionInfo -> Option({ title : Str, summary : Str })) => Try({}, Error)
	save_initial_metadata! = |Storage.{ db, .. }, session, merge| transaction!(
		db,
		|| {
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
		InputUnavailable => "No pending input"
		CompactionUnavailable => "No accepted model input available for compaction"
		BlankCompactionSummary => "Context compaction summary must not be blank"
		InvalidCompactionBoundary(id) => "Context compaction boundary ${id.to_str()} must advance to a valid model input in this session"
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
	match event {
		InstructionReceived({ session_id, .. }) => {
			_ = Database.one!(db, Queries.require_live_worker({ id: session_id }))?
		}
		SessionCreated({ session_id, .. }) => {
			if Database.optional!(db, Queries.session_info({ id: session_id }))? != None {
				return Err(NotFound)
			}
		}
		_ => {}
	}
	{ event_id, created_at } = Database.one!(db, Queries.append_event({ version: SessionEvent.version, data: SessionEvent.encode(event) }))?
	apply_event!(db, event_id, created_at, event, False)?
	Ok(event_id)
}

apply_event! : Sqlite.Connection, I64, Str, SessionEvent.Event, Bool => Try({}, Storage.Error)
apply_event! = |db, event_id, stamp, event, replaying| match event {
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
	ModelInputAccepted({ session_id, turn_id, through_id, input_tokens }) => {
		state = turn_state!(db, session_id, turn_id)?
		last = Database.one!(db, Queries.last_visible_input({ session: session_id }))?
		if state.end_id != None or last.event_id != through_id or (state.tail_id != state.input_id and !completed_batch!(db, session_id, state.tail_id)?) {
			return Err(InvalidCompactionBoundary(through_id))
		}
		Database.execute!(db, Queries.save_model_input({ session: session_id, turn: turn_id, through_id, input_tokens }))
	}
	ContextCompacted({ session_id, through_id, summary }) => {
		_ = Database.one!(db, Queries.require_live_session({ id: session_id }))?
		if summary.trim().is_empty() {
			return Err(BlankCompactionSummary)
		}
		checkpoint = checkpoint!(db, session_id)?
		if through_id <= checkpoint.after_id {
			return Err(InvalidCompactionBoundary(through_id))
		}
		input = Database.optional!(db, Queries.model_input({ session: session_id }))?
		candidate = match input {
			# Older checkpoints used the whole accepted input, including the last closed turn’s tools.
			Some(row) if replaying and row.through_id == through_id => Some(accepted_cut(row))
			_ => compaction_cut!(db, session_id, checkpoint, input)?
		}
		(request_turn, keep_receipts) = match candidate {
			Some(cut) if cut.through_id == through_id => (Some(cut.turn_id), cut.keep_receipts)
			_ if replaying and input == None and checkpoint.request_turn == None => {
				# Older writers could cut at a turn end or completed batch without proof of fit.
				end = Database.optional!(db, Queries.require_turn_end({ session: session_id, through_id }))?
				if end == None and !completed_batch!(db, session_id, through_id)? {
					return Err(InvalidCompactionBoundary(through_id))
				}
				(None, 1.I64)
			}
			_ => return Err(InvalidCompactionBoundary(through_id))
		}
		Database.execute!(db, Queries.save_context_checkpoint({ session: session_id, through_id, summary, request_turn, keep_receipts }))?
		Database.execute!(db, Queries.forget_model_input({ session: session_id }))
	}
}

completed_batch! = |db, session, id| Ok(Database.optional!(db, Queries.completed_tool_batch({ session, through_id: id }))? != None)

accepted_cut = |{ turn_id, input_id, through_id, end_id, .. }| {
	turn_id,
	input_id,
	through_id,
	keep_receipts: if end_id == None {
		1.I64
	} else {
		0.I64
	},
}

compaction_cut! = |db, session, { after_id, request_turn, .. }, input| {
	fit_through = match input {
		Some(row) if row.through_id <= after_id => return Ok(None)
		Some(row) if row.end_id == None and row.saw_tool_results == 1 => return Ok(Some(accepted_cut(row)))
		Some(row) => row.through_id
		# A checkpoint with a request turn has already used the available proof of fit.
		None if request_turn != None => return Ok(None)
		None => match Database.optional!(db, Queries.legacy_fit_opening({ session: session }))? {
			Some(row) => row.input_id
			None => return Ok(None)
		}
	}
	match Database.optional!(db, Queries.earlier_turn_cut({ session, after_id, fit_through }))? {
		Some({ turn_id, input_id, through_id }) => Ok(Some({ turn_id, input_id, through_id, keep_receipts: 0.I64 }))
		None => match Database.optional!(db, Queries.only_closed_opening({ session: session }))? {
			Some({ turn_id, input_id }) if input_id > after_id and input_id <= fit_through => Ok(Some({ turn_id, input_id, through_id: input_id, keep_receipts: 0.I64 }))
			_ => Ok(None)
		}
	}
}

checkpoint! = |db, session| match Database.optional!(db, Queries.context_checkpoint({ session: session }))? {
	Some({ through_id, summary, turn_id, preserve_from, keep_receipts, request_turn }) => Ok({ after_id: through_id, summary: Some(summary), turn_id, preserve_from, keep_receipts, request_turn })
	None => Ok({ after_id: 0.I64, summary: None, turn_id: None, preserve_from: None, keep_receipts: 0.I64, request_turn: None })
}

history! = |db, session, { after_id, preserve_from, keep_receipts, .. }, through_id| {
	var $messages = []
	for row in Database.many!(db, Queries.history({ session, after_id, through_id, preserve_from, keep_receipts }))? {
		$messages = $messages.append({ id: row.event_id, item: conversation_item(row)? })
	}
	Ok($messages)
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
