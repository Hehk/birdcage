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
		DirectSubmitted({ session_id, content, .. }) => {
			index_activity!(db, session_id, event_id)?
			Database.execute!(db, Queries.insert_message({ event_id, session: session_id, kind: "user", content, role: None, phase: None, turn: None, source: None }))
		}
		TurnStarted({ session_id, input_id }) => {
			index_activity!(db, session_id, event_id)?
			Database.execute!(db, Queries.start_turn({ turn: event_id, session: session_id, input_id }))?
			Database.execute!(db, Queries.set_open_turn({ session: session_id, turn_id: Some(event_id) }))
		}
		AssistantMessage({ session_id, turn_id, parent_id, phase, content }) => {
			advance!(db, event_id, session_id, turn_id, parent_id)?
			turn_message!(db, event_id, session_id, turn_id, "assistant", Conversation.phase_name(phase), content)
		}
		ReasoningReceived({ session_id, turn_id, parent_id, .. }) | ToolCalled({ session_id, turn_id, parent_id, .. }) | ToolReturned({ session_id, turn_id, parent_id, .. }) => advance!(db, event_id, session_id, turn_id, parent_id)
		TurnSucceeded({ session_id, turn_id, parent_id, .. }) => {
			advance!(db, event_id, session_id, turn_id, parent_id)?
			finish!(db, session_id, turn_id, event_id, "succeeded")
		}
		TurnFailed({ session_id, turn_id, parent_id, detail, .. }) => {
			advance!(db, event_id, session_id, turn_id, parent_id)?
			turn_message!(db, event_id, session_id, turn_id, "turn_failed", None, detail)?
			finish!(db, session_id, turn_id, event_id, "failed")
		}
	}

	clear! = |db| {
		for command in [
			Queries.clear_work(),
			Queries.clear_messages(),
			Queries.clear_turns(),
			Queries.clear_event_index(),
			Queries.clear_sessions(),
		] {
			Database.execute!(db, command)?
		}
		Ok({})
	}
}

index_activity! = |db, session, event_id| {
	Database.execute!(db, Queries.index_event({ event_id, session }))?
	Database.execute!(db, Queries.record_activity({ event_id, session }))
}

advance! = |db, event_id, session, turn, parent| {
	index_activity!(db, session, event_id)?
	match Database.optional!(db, Queries.advance_turn({ event_id, session, turn, parent }))? {
		Some(_) => Ok({})
		None => Err(TurnNotFound(turn))
	}
}

receive! = |db, session, event_id, role, content, source| {
	index_activity!(db, session, event_id)?
	Database.execute!(db, Queries.insert_message({ event_id, session, kind: "message_received", role: Some(role), phase: None, content, turn: None, source }))?
	Database.execute!(db, Queries.remember_input({ session, input_id: Some(event_id) }))
}

turn_message! = |db, event_id, session, turn, kind, phase, content| Database.execute!(db, Queries.insert_message({ event_id, session, kind, role: None, phase, content, turn: Some(turn), source: None }))

finish! = |db, session, turn, event_id, outcome| {
	Database.execute!(db, Queries.finish_turn({ turn, event_id: Some(event_id), outcome }))?
	Database.execute!(db, Queries.clear_session_work({ session: session }))
}
