import pf.Mailbox
import pf.Task
import pf.Stderr
import AgentIO
import AgentSession
import App
import Conversation
import MessageDelivery
import Repl
import RouterAgent
import Session
import Storage
import WorkerAgent
import events.Sync

AppRuntime := [].{
	Receipt : Try(Str, Str)
	DeleteResult : Try({}, Storage.Error)
	SubmissionResult : Try({}, [Closed, Conflict, UnknownSession, EmptyInstruction, SubmissionFailed(Str)])
	Inbox : Mailbox([Action(App.Action(Mailbox(Receipt))), Submit(MessageDelivery.Request, Storage.Option(Mailbox(SubmissionResult))), Delete(Str, Mailbox(DeleteResult))])
	Replay : { sync : Sync, state : App.State }

	submit! : Inbox, MessageDelivery.Request => SubmissionResult
	submit! = |inbox, submission| match submission.client_message_id {
		None => inbox.send!(Submit(submission, None)).map_err(|Closed| Closed)
		Some(_) => ask!(inbox, |reply| Submit(submission, Some(reply))) ?? Err(Closed)
	}

	delete_session! : Inbox, Str => Try(DeleteResult, [Closed])
	delete_session! = |inbox, id| ask!(inbox, |reply| Delete(id, reply))

	boot! : Storage => Try(Replay, Str)
	boot! = |storage| replay!(storage, { sync: Sync.init(0), state: App.init() })

	# One owner orders commands and replay. No model or tool runs on this fiber.
	run! : Inbox, Storage, Str, Replay => Try({}, Str)
	run! = |inbox, storage, key, initial| {
		var $sync = initial.sync
		var $state = drain!(inbox, storage, key, App.caught_up(initial.state))
		while True {
			match inbox.next!() {
				Wake => match replay!(storage, { sync: $sync, state: $state }) {
					Ok({ sync, state }) => {
						$sync = sync
						$state = drain!(inbox, storage, key, App.caught_up(state))
					}
					Err(detail) => {
						stop!(inbox)
						return Err(detail)
					}
				}
				Message(Action(action)) => {
					$state = drain!(inbox, storage, key, App.update($state, action))
				}
				Message(Submit(submission, reply)) => {
					result = storage.record_submission!(App.router_session_id, submission)
					acknowledge!(submission, reply, result)
					match result {
						Ok(Duplicate(to)) => {
							$state = drain!(inbox, storage, key, ($state, App.retry_submission($state, to)))
						}
						_ => {}
					}
				}
				Message(Delete(id, reply)) => {
					_ = reply.send!(storage.delete_session!(id))
				}
				Closed => return Ok({})
			}
		}
	}
}

replay! : Storage, AppRuntime.Replay => Try(AppRuntime.Replay, Str)
replay! = |storage, replay| {
	var $state = replay.state
	var $step = Sync.update(replay.sync, Sync)
	while True {
		(sync, effect) = $step
		match effect {
			Fetch(id, after) => {
				batch = storage.replay_batch!(after).map_err(|detail| "Could not replay after ${after.to_str()}: ${detail}")?
				$step = Sync.update(sync, BatchResult(id, Ok(batch)))
			}
			Apply(id, page) => {
				$state = App.replay($state, page.events)
				$step = Sync.update(sync, ApplyResult(id, True))
			}
			Synced(_) => return Ok({ sync, state: $state })
			_ => return Err("Invalid replay at cursor ${Sync.cursor(sync).to_str()}: ${Str.inspect(effect)}")
		}
	}
}

stop! : AppRuntime.Inbox => {}
stop! = |inbox| {
	# Accepted requests can already be waiting on their own receipt mailbox.
	inbox.close!()
	while True {
		match inbox.next!() {
			Message(Submit(_, Some(reply))) => reply.close!()
			Message(Delete(_, reply)) => reply.close!()
			Message(Action(SendRequested(_, _, _, reply))) => reply.close!()
			Closed => return {}
			_ => {}
		}
	}
}

submission_receipt : Try(MessageDelivery.RecordResult, Storage.Error) -> AppRuntime.SubmissionResult
submission_receipt = |result| match result {
	Ok(Conflict) => Err(Conflict)
	Ok(_) => Ok({})
	Err(NotFound) => Err(UnknownSession)
	Err(EmptyInstruction) => Err(EmptyInstruction)
	Err(error) => Err(SubmissionFailed(Storage.error_message(error)))
}

expect [
	submission_receipt(Ok(Recorded("router"))) == Ok({}),
	submission_receipt(Ok(Duplicate("router"))) == Ok({}),
	submission_receipt(Ok(Conflict)) == Err(Conflict),
	submission_receipt(Err(NotFound)) == Err(UnknownSession),
	submission_receipt(Err(EmptyInstruction)) == Err(EmptyInstruction),
	submission_receipt(Err(UnknownEvent("event 262 version 2"))) == Err(SubmissionFailed("Unexpected session event: event 262 version 2")),
].all(|check| check)

acknowledge! = |submission, reply, result| match reply {
	Some(mailbox) => {
		_ = mailbox.send!(submission_receipt(result))
		{}
	}
	None => match result {
		Err(error) => {
			to = match submission.to {
				Some(id) => id
				None => App.router_session_id
			}
			Stderr.line!("Session ${to}: ${Storage.error_message(error)}")
		}
		Ok(_) => {}
	}
}

drain! : AppRuntime.Inbox, Storage, Str, (App.State, List(App.Effect(Mailbox(AppRuntime.Receipt)))) => App.State
drain! = |inbox, storage, key, (initial, effects)| {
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
			# Serialize input and delete writes with this ACK so it advances the calling turn before replay.
			# Replay delivers inputs to other sessions, but must not re-inject the ACKed outputs.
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
	{ id, input_id, messages, first_turn_id, auto_title } = storage.open_turn!(session).map_err(Storage.error_message)?
	{ opening, events } = conversation_input(input_id, messages)?
	conversation = Conversation.init([]).apply(events)?
	if session == App.router_session_id {
		return Ok({ id, conversation, follow_up: None })
	}
	Session.prepare_workspace!(storage, session).map_err(|error| workspace_error(session, error))?
	follow_up = if first_turn_id == id and auto_title.is_empty() {
		InitialMetadata(opening)
	} else {
		None
	}
	Ok({ id, conversation, follow_up })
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
generate_metadata! = |storage, key, session, opening| match WorkerAgent.request_metadata!(key, opening) {
	Ok(metadata) => {
		_ = storage.save_initial_metadata!(session, |info| merge_initial_metadata(metadata, info))
		{}
	}
	Err(_) => {}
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
commit! = |storage, session, turn, write| {
	changes = turn_changes(session, turn, write)
	result = storage.append_events!(session, turn, changes)?
	match (result, write) {
		(Appended(events), Accept(_)) => Ok(BlockAccepted(events.keep_if(is_tool_call).map(|row| row.id)))
		(Appended(_), Save(_, _)) => Ok(ResultSaved)
		(_, Fail(_)) => Ok(FailureSaved)
		(AlreadyClosed, Accept(items)) if Conversation.ends_turn(items) => Ok(BlockAccepted([]))
		(AlreadyClosed, _) => Err(TurnNotFound(turn))
	}
}

is_tool_call = |row| match row.event {
	ToolCalled(_) => True
	_ => False
}

turn_changes : Str, I64, AgentSession.Write -> List(Storage.TurnChange)
turn_changes = |session, turn, write| match write {
	Accept(items) => {
		replies = items.map(|item| Reply(item))
		if Conversation.ends_turn(items) {
			replies.append(Succeeded)
		} else {
			replies
		}
	}
	Save(call, output) => [Result(call.event_id, output)]
	Fail(detail) if session == App.router_session_id => [Failed("Routing stopped for turn ${turn.to_str()}: ${detail}")]
	Fail(detail) => [Failed("Session ${session} failed: ${detail}")]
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

deliver! : Storage, App.Delivery(mailbox) => Try(I64, Str)
deliver! = |storage, { via, to, content }| {
	recorded = match via {
		Summary(from, _) => storage.record!(ReportReceived({ session_id: to, worker_id: from, summary: content }))
		Create(turn, _) | To(turn, _) => {
			source = storage.turn_input!(App.router_session_id, turn).map_err(Storage.error_message)?
			instruction = InstructionReceived({ session_id: to, source, content, client_message_id: None })
			match via {
				Create(_, _) => storage.record_pair!(SessionCreated({ session_id: to, kind: Worker, title: None }), |_| instruction)
				_ => storage.record!(instruction)
			}
		}
	}
	recorded.map_err(Storage.error_message)
}
