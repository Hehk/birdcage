import pf.Mailbox
import pf.Task
import pf.Stderr
import AgentSession
import App
import Compaction
import Conversation
import Repl
import RouterAgent
import Session
import SessionEvent
import Storage
import WorkerAgent

AppRuntime := [].{
	Receipt : Try(Str, Str)
	DeleteResult : Try({}, Storage.Error)
	Inbox : Mailbox([Action(App.Action(Mailbox(Receipt))), Delete(Str, Mailbox(DeleteResult))])

	submit! : Inbox, App.Submission => Try({}, [Closed])
	submit! = |inbox, submission| inbox.send!(Action(Submit(submission)))

	delete_session! : Inbox, Str => Try(DeleteResult, [Closed])
	delete_session! = |inbox, id| ask!(inbox, |reply| Delete(id, reply))

	# One owner orders deliveries and commits. No model or tool runs on this fiber.
	run! : Inbox, Storage, Str, List(Str) => {}
	run! = |inbox, storage, key, pending| {
		(initial, loads) = App.init(pending)
		var $state = drain!(inbox, storage, key, initial, loads)
		while True {
			match inbox.receive!() {
				Ok(Action(action)) => {
					(next, effects) = App.update($state, action)
					$state = drain!(inbox, storage, key, next, effects)
				}
				Ok(Delete(id, reply)) => {
					result = storage.delete_session!(id)
					if result.is_ok() {
						$state = App.remove($state, id)
					}
					_ = reply.send!(result)
				}
				Err(Closed) => return {}
			}
		}
	}
}

drain! : AppRuntime.Inbox, Storage, Str, App.State, List(App.Effect(Mailbox(AppRuntime.Receipt))) => App.State
drain! = |inbox, storage, key, initial, effects| {
	var $state = initial
	var $queue = effects
	while True {
		(effect, remaining) = match $queue {
			[] => break
			[first, .. as rest] => (first, rest)
		}
		$queue = remaining
		resulting_action = match effect {
			Deliver(delivery) => Some(DeliveryFinished(delivery, deliver!(storage, delivery)))
			Send(mailbox, value) => {
				_ = mailbox.send!(value)
				None
			}
			Load(id) => match load!(storage, id) {
				Ok(opening) => Some(Loaded(id, opening))
				Err(detail) => Some(Interrupted(id, detail))
			}
			Commit(id, turn, write) => match commit!(storage, id, turn, write) {
				Ok(ack) => Some(SessionAction(id, Committed(ack)))
				Err(error) => Some(Interrupted(id, Storage.error_message(error)))
			}
			Launch(id, request, job) => match Task.run!(|| perform!(inbox, storage, key, id, request, job)) {
				Ok({}) => None
				Err(error) => Some(Interrupted(id, Str.inspect(error)))
			}
			GenerateMetadata(id, opening) => {
				if $state.sessions.contains(id) {
					_ = Task.run!(|| generate_metadata!(storage, key, id, opening))
				}
				None
			}
			Report(id, detail) => {
				Stderr.line!("Session ${id}: ${detail}")
				None
			}
		}
		match resulting_action {
			Some(event) => {
				(next, follow_up) = App.update($state, event)
				$state = next
				$queue = follow_up.concat($queue)
			}
			None => {}
		}
	}
	$state
}

load! : Storage, Str => Try(App.Opening, Str)
load! = |storage, session| {
	{ id, opening, conversation, first_turn_id, auto_title, input_tokens } = restore!(storage, session).map_err(Storage.error_message)?
	if session == App.router_session_id {
		return Ok({ id, conversation, input_tokens, follow_up: None })
	}
	Session.prepare_workspace!(storage, session).map_err(|error| workspace_error(session, error))?
	follow_up = if first_turn_id == id and auto_title.is_empty() {
		InitialMetadata(opening)
	} else {
		None
	}
	Ok({ id, conversation, input_tokens, follow_up })
}

restore! = |storage, session| {
	{ id, input_id, messages, first_turn_id, auto_title, summary, initial_round, input_tokens } = Storage.open_turn!(storage, session)?
	{ opening, events } = conversation_input(input_id, messages).map_err(|detail| DecodeFailed(detail))?
	conversation = Conversation.restore(summary, initial_round, events).map_err(|detail| DecodeFailed(detail))?
	Ok({ id, opening, conversation, first_turn_id, auto_title, input_tokens })
}

conversation_input : I64, List(Storage.SessionMessage) -> Try({ opening : Str, events : List(Conversation.Event) }, Str)
conversation_input = |input_id, messages| {
	var $opening = None
	var $events = []
	for { id, item } in messages {
		match item {
			# Direct deliveries are context for the router's next turn, not its current one.
			Message({ role: Direct, .. }) if id >= input_id => {}
			Message(message) if id == input_id => {
				$opening = Some(message.content)
				$events = $events.append(item)
			}
			_ => {
				$events = $events.append(item)
			}
		}
	}
	match $opening {
		Some(opening) => Ok({ opening, events: $events })
		None => Err("Missing opening message")
	}
}

workspace_error = |id, error| match error {
	InvalidSessionId => "Invalid session ID"
	CreateWorkspaceFailed(io) => "Could not create workspace for session ${id}: ${Str.inspect(io)}"
}

generate_metadata! : Storage, Str, Str, Str => {}
generate_metadata! = |storage, key, session, opening| {
	match WorkerAgent.request_metadata!(key, opening) {
		Ok(metadata) => {
			_ = storage.save_initial_metadata!(session, |info| merge_initial_metadata(metadata, info))
			{}
		}
		Err(_) => {}
	}
}

merge_initial_metadata : WorkerAgent.Metadata, Storage.SessionInfo -> Storage.Option(WorkerAgent.Metadata)
merge_initial_metadata = |metadata, info| {
	if info.kind != "worker" {
		return None
	}
	title = if info.auto_title == "" {
		metadata.title
	} else {
		info.auto_title
	}
	summary = if info.summary == "" {
		metadata.summary
	} else {
		info.summary
	}
	Some({ title, summary })
}

commit! : Storage, Str, I64, AgentSession.Write => Try(AgentSession.Ack, Storage.Error)
commit! = |storage, session, turn, write| match write {
	SaveContext({ through_id, summary }) => {
		_ = storage.record!(ContextCompacted({ session_id: session, through_id, summary }))?
		# The durable suffix includes receipts delivered while the summary was in flight.
		restored = restore!(storage, session)?
		Ok(ContextSaved(restored.conversation))
	}
	Accept({ replies: items, input_tokens, reasoning_omitted }) => {
		replies = items.map(|item| Reply(item))
		finished = Conversation.ends_turn(items)
		changes = if finished {
			replies.append(Succeeded)
		} else {
			replies
		}
		match storage.append_events!(session, turn, Response({ input_tokens, reasoning_omitted }, changes))? {
			Appended(events) => Ok(BlockAccepted(events.keep_if(is_tool_call).map(|row| row.id)))
			AlreadyClosed if finished => Ok(BlockAccepted([]))
			AlreadyClosed => Err(TurnNotFound(turn))
		}
	}
	Save(call, output) => match storage.append_events!(session, turn, Step(Result(call.event_id, output)))? {
		Appended(_) => Ok(ResultSaved)
		AlreadyClosed => Err(TurnNotFound(turn))
	}
	Fail(detail) => {
		message = if session == App.router_session_id {
			"Routing stopped for turn ${turn.to_str()}: ${detail}"
		} else {
			"Session ${session} failed: ${detail}"
		}
		_ = storage.append_events!(session, turn, Step(Failed(message)))?
		Ok(FailureSaved)
	}
}

is_tool_call = |row| match row.event {
	ToolCalled(_) => True
	_ => False
}

ask! = |inbox, build| {
	reply = Mailbox.new!()
	result = match inbox.send!(build(reply)) {
		Ok({}) => reply.receive!()
		Err(Closed) => Err(Closed)
	}
	reply.close!()
	result
}

send! : AppRuntime.Inbox, Str, AgentSession.Request, AgentSession.Send => AppRuntime.Receipt
send! = |inbox, id, request, message| ask!(inbox, |reply| Action(SendRequested(id, request, message, reply))) ?? Err("Application stopped")

perform! : AppRuntime.Inbox, Storage, Str, Str, AgentSession.Request, AgentSession.Job => {}
perform! = |inbox, storage, key, id, request, job| {
	router = id == App.router_session_id
	event = match job {
		Compact(rejected_omitted) => {
			format = if router {
				Conversation.with_roles
			} else {
				|items| items
			}
			result = match compact!(storage, key, id, request.turn, format, rejected_omitted) {
				Ok(value) => value
				Err(detail) => {
					Stderr.line!("Session ${id}: compaction skipped: ${detail}")
					None
				}
			}
			Compacted(request, result)
		}
		Model(conversation) => {
			response = if router {
				RouterAgent.model!(key, conversation)
			} else {
				WorkerAgent.model!(key, conversation)
			}
			ModelReplied(request, response)
		}
		Tool(call) => {
			runtime = Repl.{
				storage,
				workspace: Session.workspace(storage, id),
				agent: if router {
					Router
				} else {
					Worker
				},
				send: |message| send!(inbox, id, request, message),
			}
			ToolCompleted(request, run_tool!(runtime, call))
		}
	}
	match inbox.send!(Action(SessionAction(id, event))) {
		Ok({}) => {}
		Err(Closed) => Stderr.line!("Session ${id}: application stopped before job completion")
	}
}

compact! : Storage, Str, Str, I64, (List(Conversation.Item) -> List(Conversation.Item)), [None, Some(Bool)] => Try([None, Some(AgentSession.Checkpoint)], Str)
compact! = |storage, key, session, turn, format, rejected_omitted| {
	input = match storage.compaction_input!(session, turn) {
		Ok(value) => value
		Err(CompactionUnavailable) => return Ok(None)
		Err(error) => return Err(Storage.error_message(error))
	}
	reasoning_omitted = match compaction_reasoning(input.reasoning_omitted, rejected_omitted) {
		Some(flag) => flag
		None => return Ok(None)
	}
	prior = Conversation.restore(input.summary, 0, input.events)?
	summary = Compaction.summarize!(key, format(prior.history), reasoning_omitted)?
	Ok(Some({ through_id: input.through_id, summary }))
}

compaction_reasoning : [None, Some(Bool)], [None, Some(Bool)] -> [None, Some(Bool)]
compaction_reasoning = |accepted, rejected| match rejected {
	Some(_) => rejected
	None => accepted
}

expect compaction_reasoning(Some(True), Some(False)) == Some(False)
expect compaction_reasoning(Some(False), Some(True)) == Some(True)
expect [False, True].all(|flag| compaction_reasoning(None, Some(flag)) == Some(flag))
expect [False, True].all(|flag| compaction_reasoning(Some(flag), None) == Some(flag))
expect compaction_reasoning(None, None) == None

run_tool! : Repl, Conversation.PendingCall => Try(Str, Str)
run_tool! = |runtime, { event_id, call }| {
	result = match call.tool {
		Repl({ source }) => runtime.run!(event_id, source)?
	}
	match result {
		Ok(text) => Ok(text)
		Err(detail) => Ok("Error: ${detail}")
	}
}

deliver! : Storage, App.Delivery(mailbox) => Try(App.Incoming, Str)
deliver! = |storage, { via, to, content }| {
	match via {
		Chat => {}
		_ if content.trim().is_empty() => return Err("Expected a nonempty instruction")
		_ => {}
	}
	recorded = match via {
		Chat => storage.record!(UserReceived({ session_id: to, content }))
		Direct => {
			if !Session.is_session_id(to) {
				return Err("Session not found")
			}
			storage.record_pair!(
				DirectSubmitted({ session_id: App.router_session_id, to, content }),
				|source| InstructionReceived({ session_id: to, source, content }),
			)
		}
		Summary(from, _) => {
			report = { session_id: to, worker_id: from, summary: content }
			id = storage.record!(ReportReceived(report)).map_err(Storage.error_message)?
			return Ok({ id, message: { role: Worker, content: SessionEvent.report_text(report) } })
		}
		Create(turn, _) | To(turn, _) => {
			source = storage.turn_input!(App.router_session_id, turn).map_err(Storage.error_message)?
			instruction = InstructionReceived({ session_id: to, source, content })
			match via {
				Create(_, _) => storage.record_pair!(SessionCreated({ session_id: to, kind: Worker, title: None }), |_| instruction)
				_ => storage.record!(instruction)
			}
		}
	}
	Ok({ id: recorded.map_err(Storage.error_message)?, message: { role: User, content } })
}
