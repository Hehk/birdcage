import Conversation
import Database
import Queries
import SessionEvent

SessionProjection := [].{
	apply! = |db, event_id, stamp, { session, fact }| match fact {
		SessionCreated({ kind, title }) => {
			name = match kind {
				Router => "router"
				Worker => "worker"
			}
			Database.execute!(db, Queries.create_session({ id: session, kind: name, title, stamp }))
		}
		InitialMetadata({ title, summary }) => Database.one!(db, Queries.save_initial_metadata({ id: session, title, summary, stamp })).map_ok(|_| {})
		SessionRenamed(title) => Database.one!(db, Queries.rename_session({ id: session, title, stamp })).map_ok(|_| {})
		SessionDeleted => Database.one!(db, Queries.delete_session({ id: session, stamp })).map_ok(|_| {})
		_ => {
			Database.execute!(db, Queries.index_event({ event_id, session }))?
			Database.execute!(db, Queries.record_activity({ event_id, session }))?
			match fact {
				UserReceived(content) => receive!(db, session, event_id, "user", content, None)
				ReportReceived(report) => receive!(db, session, event_id, "worker", SessionEvent.report_text(report), None)
				InstructionReceived({ content, source }) => {
					_ = Database.one!(db, Queries.require_live_worker({ id: session }))?
					receive!(db, session, event_id, "user", content, Some(source))
				}
				DirectSubmitted({ content, .. }) => Database.execute!(db, Queries.insert_message({ event_id, session, kind: "user", content, role: None, phase: None, turn: None, source: None }))
				TurnStarted(input_id) => {
					work = Database.one!(db, Queries.session_work({ session: session }))?
					if work.pending_input_id != Some(input_id) or work.open_turn_id != None {
						return Err(InputUnavailable)
					}
					Database.execute!(db, Queries.start_turn({ turn: event_id, session, input_id }))?
					Database.execute!(db, Queries.set_open_turn({ session, turn_id: Some(event_id) }))
				}
				TurnAdvanced(change) => advance!(db, session, event_id, change)
				_ => Err(UnexpectedRow)
			}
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

advance! = |db, session, event_id, { turn, parent, step }| {
	{ input_id } = match Database.optional!(db, Queries.advance_turn({ event_id, session, turn, parent }))? {
		Some(row) => row
		None => return Err(TurnNotFound(turn))
	}
	match step {
		Assistant(content, phase) => turn_message!(db, event_id, session, turn, "assistant", Conversation.phase_name(phase), content)
		Reasoning(content) => Database.execute!(db, Queries.insert_reasoning({ event_id, session, turn, content }))
		ToolCalled({ call_id, tool: Repl({ source }) }) => {
			if call_id.trim().is_empty() {
				return Err(DecodeFailed("tool call ID"))
			}
			Database.execute!(db, Queries.insert_call({ event_id, session, turn, call_id, source }))
		}
		ToolReturned({ call_event_id, output }) => {
			match SessionProjection.next_call!(db, turn)? {
				Some(call) if call.event_id == call_event_id => Database.execute!(db, Queries.insert_result({ event_id, call_event_id, output }))
				_ => Err(CallNotFound(call_event_id))
			}
		}
		Succeeded(input) if input == input_id => finish!(db, session, turn, event_id, "succeeded")
		Failed({ input, detail }) if input == input_id => {
			turn_message!(db, event_id, session, turn, "turn_failed", None, detail)?
			finish!(db, session, turn, event_id, "failed")
		}
		Succeeded(_) | Failed(_) => Err(InputUnavailable)
	}
}

receive! = |db, session, event_id, role, content, source| {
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
