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
		InstructionReceived({ session_id, content, source }) => {
			_ = Database.one!(db, Queries.require_live_worker({ id: session_id }))?
			receive!(db, session_id, event_id, "user", content, Some(source))
		}
		DirectSubmitted({ session_id, content, .. }) => {
			index_activity!(db, session_id, event_id)?
			Database.execute!(db, Queries.insert_message({ event_id, session: session_id, kind: "user", content, role: None, phase: None, turn: None, source: None }))
		}
		TurnStarted({ session_id, input_id }) => {
			index_activity!(db, session_id, event_id)?
			work = Database.one!(db, Queries.session_work({ session: session_id }))?
			if work.pending_input_id != Some(input_id) or work.open_turn_id != None {
				return Err(InputUnavailable)
			}
			Database.execute!(db, Queries.start_turn({ turn: event_id, session: session_id, input_id }))?
			Database.execute!(db, Queries.set_open_turn({ session: session_id, turn_id: Some(event_id) }))
		}
		AssistantMessage(payload) => {
			_ = advance!(db, event_id, payload)?
			turn_message!(db, event_id, payload.session_id, payload.turn_id, "assistant", Conversation.phase_name(payload.phase), payload.content)
		}
		ReasoningReceived(payload) => {
			_ = advance!(db, event_id, payload)?
			Database.execute!(db, Queries.insert_reasoning({ event_id, session: payload.session_id, turn: payload.turn_id, content: payload.content }))
		}
		ToolCalled(payload) => {
			_ = advance!(db, event_id, payload)?
			{ session_id, turn_id, call_id, tool, .. } = payload
			Repl({ source }) = tool
			if call_id.trim().is_empty() {
				return Err(DecodeFailed("tool call ID"))
			}
			Database.execute!(db, Queries.insert_call({ event_id, session: session_id, turn: turn_id, call_id, source }))
		}
		ToolReturned(payload) => {
			_ = advance!(db, event_id, payload)?
			{ call_event_id, output, turn_id, .. } = payload
			match SessionProjection.next_call!(db, turn_id)? {
				Some(call) if call.event_id == call_event_id => Database.execute!(db, Queries.insert_result({ event_id, call_event_id, output }))
				_ => Err(CallNotFound(call_event_id))
			}
		}
		TurnSucceeded(payload) => {
			check_input!(db, event_id, payload)?
			finish!(db, payload.session_id, payload.turn_id, event_id, "succeeded")
		}
		TurnFailed(payload) => {
			check_input!(db, event_id, payload)?
			turn_message!(db, event_id, payload.session_id, payload.turn_id, "turn_failed", None, payload.detail)?
			finish!(db, payload.session_id, payload.turn_id, event_id, "failed")
		}
	}

	clear! = |db| {
		for command in [
			Queries.clear_work(),
			Queries.clear_results(),
			Queries.clear_calls(),
			Queries.clear_reasoning(),
			Queries.clear_messages(),
			Queries.clear_turns(),
			Queries.clear_event_index(),
			Queries.clear_sessions(),
		] {
			Database.execute!(db, command)?
		}
		Ok({})
	}

	opening! = |db, event_id| {
		row = Database.one!(db, Queries.opening_message({ event_id: event_id }))?
		message = incoming(row.event_id, row.message_role, row.content)?
		Ok({ id: row.event_id, message })
	}

	history! = |db, session, opening| {
		var $events : List((I64, Conversation.Event))
		var $events = []
		for row in Database.many!(db, Queries.conversation_messages({ session, opening }))? {
			$events = $events.append((row.event_id, message_event(row)?))
		}
		for { event_id, content } in Database.many!(db, Queries.conversation_reasoning({ session: session }))? {
			$events = $events.append((event_id, Reasoning(content)))
		}
		for { event_id, call_id, source } in Database.many!(db, Queries.conversation_calls({ session: session }))? {
			$events = $events.append((event_id, Call(event_id, { call_id, tool: Repl({ source: source }) })))
		}
		for { event_id, call_event_id, output } in Database.many!(db, Queries.conversation_results({ session: session }))? {
			$events = $events.append((event_id, ToolResult({ call_event_id, output })))
		}
		for { event_id } in Database.many!(db, Queries.successful_turns({ session: session }))? {
			$events = $events.append((event_id, Finished(Ok({}))))
		}
		Ok(
			$events.sort_with(
				|(a, _), (b, _)| if a < b {
					Before
				} else if a > b {
					After
				} else {
					Same
				},
			).map(|(_, event)| event),
		)
	}

	next_call! = |db, turn| Database.optional!(db, Queries.next_call({ turn: turn })).map_ok(
		|row| match row {
			None => None
			Some({ event_id, call_id, source }) => Some({ event_id, call: { call_id, tool: Repl({ source: source }) } })
		},
	)
}

index_activity! = |db, session, event_id| {
	Database.execute!(db, Queries.index_event({ event_id, session }))?
	Database.execute!(db, Queries.record_activity({ event_id, session }))
}

advance! = |db, event_id, { session_id, turn_id, parent_id, .. }| {
	index_activity!(db, session_id, event_id)?
	match Database.optional!(db, Queries.advance_turn({ event_id, session: session_id, turn: turn_id, parent: parent_id }))? {
		Some({ input_id }) => Ok(input_id)
		None => Err(TurnNotFound(turn_id))
	}
}

check_input! = |db, event_id, payload| {
	actual = advance!(db, event_id, payload)?
	if actual == payload.input_id {
		Ok({})
	} else {
		Err(InputUnavailable)
	}
}

receive! = |db, session, event_id, role, content, source| {
	index_activity!(db, session, event_id)?
	work = Database.one!(db, Queries.session_work({ session: session }))?
	Database.execute!(db, Queries.insert_message({ event_id, session, kind: "message_received", role: Some(role), phase: None, content, turn: None, source }))?
	if work.pending_input_id == None {
		Database.execute!(db, Queries.remember_input({ session, input_id: Some(event_id) }))?
	}
	Ok({})
}

turn_message! = |db, event_id, session, turn, kind, phase, content| Database.execute!(db, Queries.insert_message({ event_id, session, kind, role: None, phase, content, turn: Some(turn), source: None }))

finish! = |db, session, turn, event_id, outcome| {
	if SessionProjection.next_call!(db, turn)? != None {
		return Err(UnexpectedRow)
	}
	Database.execute!(db, Queries.finish_turn({ turn, event_id: Some(event_id), outcome }))?
	Database.execute!(db, Queries.clear_session_work({ session: session }))
}

incoming : I64, Queries.Option(Str), Str -> Try(Conversation.Message, [DecodeFailed(Str)])
incoming = |id, message_role, content| {
	role = match message_role {
		Some("user") => User
		Some("worker") => Worker
		_ => return Err(DecodeFailed("event ${id.to_str()} message role"))
	}
	Ok({ role, content })
}

message_event = |{ event_id, kind, message_role, phase, content }| match kind {
	"message_received" => Ok(Message(incoming(event_id, message_role, content)?))
	"user" => Ok(Message({ role: Direct, content }))
	"assistant" => {
		parsed = Conversation.parse_phase(phase).map_err(|InvalidPhase(name)| DecodeFailed("event ${event_id.to_str()} phase: ${name}"))?
		Ok(Assistant(content, parsed))
	}
	"turn_failed" => Ok(Finished(Err(content)))
	_ => Err(UnknownEvent(kind))
}
