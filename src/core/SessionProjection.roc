import Conversation
import Database
import Queries
import SessionEvent

SessionProjection := [].{
	apply! : _, I64, Str, SessionEvent.Event => _
	apply! = |db, event_id, stamp, event| match event {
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
		DirectSubmitted({ session_id, content, .. }) => save!(db, message(event_id, session_id, "user", content))
		TurnStarted({ session_id, input_id }) => {
			Database.execute!(db, Queries.record_activity({ event_id, session: session_id }))?
			Database.execute!(db, Queries.start_turn({ turn: event_id, session: session_id, input_id }))?
			Database.execute!(db, Queries.set_open_turn({ session: session_id, turn_id: Some(event_id) }))
		}
		AssistantMessage(p) => {
			row = message(event_id, p.session_id, "assistant", p.content)
			advance!(db, p, { ..row, phase: Conversation.phase_name(p.phase) })
		}
		ReasoningReceived(p) => advance!(db, p, message(event_id, p.session_id, "reasoning", p.content))
		ToolCalled(p) => {
			Repl({ source }) = p.tool
			row = message(event_id, p.session_id, "tool_call", source)
			advance!(db, p, { ..row, call_id: Some(p.call_id) })
		}
		ToolReturned(p) => {
			row = message(event_id, p.session_id, "tool_result", p.output)
			advance!(db, p, { ..row, call_event_id: Some(p.call_event_id) })
		}
		TurnSucceeded(p) => finish!(db, p, event_id, "succeeded", "")
		TurnFailed(p) => finish!(db, p, event_id, "failed", p.detail)
	}

	clear! = |db| {
		for command in [
			Queries.clear_work(),
			Queries.clear_messages(),
			Queries.clear_turns(),
			Queries.clear_sessions(),
		] {
			Database.execute!(db, command)?
		}
		Ok({})
	}
}

message = |event_id, session, kind, content| {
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
	row = message(event_id, session, "message_received", content)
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
	advance!(db, payload, message(event_id, payload.session_id, "turn_${outcome}", content))?
	Database.execute!(db, Queries.finish_turn({ turn: payload.turn_id, event_id: Some(event_id), outcome }))?
	Database.execute!(db, Queries.clear_session_work({ session: payload.session_id }))
}
