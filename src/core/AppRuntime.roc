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
	{ id, input_id, first_turn_id, auto_title, accepted_input_tokens: input_tokens } = storage.open_turn!(session)?
	checkpoint = storage.checkpoint!(session)?
	messages = history!(storage, session, checkpoint, None)?
	round = match checkpoint {
		Some(row) if row.turn_id == id => row.rounds
		_ => 0
	}
	{ opening, events } = conversation_input(input_id, messages).map_err(|detail| DecodeFailed(detail))?
	conversation = Conversation.restore(checkpoint_summary(checkpoint), round, events).map_err(|detail| DecodeFailed(detail))?
	Ok({ id, opening, conversation, first_turn_id, auto_title, input_tokens })
}

checkpoint_end = |checkpoint| match checkpoint {
	Some(row) => row.through_id
	None => 0
}

checkpoint_summary = |checkpoint| match checkpoint {
	Some(row) => Some(row.summary)
	None => None
}

# A positive count marks a cut made mid-turn, even after that turn closes.
history! = |storage, session, checkpoint, through_id| match checkpoint {
	None => storage.history!(session, 0, 0, through_id)
	Some(row) => storage.history!(session, row.preserve_from, row.through_id, through_id).map_ok(
		|messages| messages.keep_if(|message| message.id > row.through_id or retain_receipt(row.rounds > 0, message.item)),
	)
}

retain_receipt : Bool, Conversation.Event -> Bool
retain_receipt = |active_cut, item| match item {
	Message({ role: Direct, .. }) => True
	Message({ role: User, .. }) | Message({ role: Worker, .. }) => active_cut
	_ => False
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
	SaveContext({ turn_id, through_id, summary, rounds }) => {
		_ = storage.record!(ContextCompacted({ session_id: session, turn_id, through_id, summary, rounds }))?
		# The durable suffix includes receipts delivered while the summary was in flight.
		restored = restore!(storage, session)?
		Ok(ContextSaved(restored.conversation))
	}
	Accept({ replies: items, input_tokens, reasoning_omitted }) => {
		# The owner discards replies interrupted by a new receipt before accepting them.
		through_id = storage.last_non_direct_message!(session)?
		replies = match items {
			[first, .. as rest] => rest.map(|item| Reply(item, None)).prepend(Reply(first, Some({ through_id, input_tokens, reasoning_omitted })))
			[] => return Err(DecodeFailed("Accepted response has no reply"))
		}
		finished = Conversation.ends_turn(items)
		changes = if finished {
			replies.append(Succeeded)
		} else {
			replies
		}
		match storage.append_events!(session, turn, changes)? {
			Appended(events) => Ok(BlockAccepted(events.keep_if(is_tool_call).map(|row| row.id)))
			AlreadyClosed if finished => Ok(BlockAccepted([]))
			AlreadyClosed => Err(TurnNotFound(turn))
		}
	}
	Save(call, output) => match storage.append_events!(session, turn, [Result(call.event_id, output)])? {
		Appended(_) => Ok(ResultSaved)
		AlreadyClosed => Err(TurnNotFound(turn))
	}
	Fail(detail) => {
		message = if session == App.router_session_id {
			"Routing stopped for turn ${turn.to_str()}: ${detail}"
		} else {
			"Session ${session} failed: ${detail}"
		}
		_ = storage.append_events!(session, turn, [Failed(message)])?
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
	input = match compaction_source!(storage, session, turn).map_err(Storage.error_message)? {
		Some(value) => value
		None => return Ok(None)
	}
	prior = summary_prefix(input.checkpoint, input.events)?
	summary = Compaction.summarize!(key, format(prior.history), compaction_reasoning(input.reasoning_omitted, rejected_omitted))?
	{ turn_id, through_id, .. } = input.cut
	rounds = if turn_id == turn {
		prior.round
	} else {
		0
	}
	Ok(Some({ turn_id, through_id, summary, rounds }))
}

Cut : { turn_id : I64, input_id : I64, through_id : I64 }

compaction_source! = |storage, session, turn| {
	input = match storage.accepted_input!(session, turn)? {
		Some(row) => row
		None => return Ok(None)
	}
	checkpoint = storage.checkpoint!(session)?
	after_id = checkpoint_end(checkpoint)
	if input.through_id <= after_id {
		return Ok(None)
	}
	cut = if input.turn_id == turn and input.saw_tool_results {
		{ turn_id: input.turn_id, input_id: input.input_id, through_id: input.through_id }
	} else {
		closed = storage.closed_turns!(session, after_id)?
		match closed_cut(closed, after_id, input.through_id) {
			Some(row) => row
			None => return Ok(None)
		}
	}
	messages = history!(storage, session, checkpoint, Some(cut.through_id))?
	events = summary_events(cut.input_id, cut.turn_id == turn, messages)
	if events.is_empty() {
		return Ok(None)
	}
	Ok(Some({ cut, checkpoint, events, reasoning_omitted: input.reasoning_omitted }))
}

closed_cut : List(Storage.ClosedTurn), I64, I64 -> [None, Some(Cut)]
closed_cut = |closed, after_id, accepted_through| match closed {
	[{ turn_id, input_id, .. }] if after_id == 0 and input_id <= accepted_through =>
		Some({ turn_id, input_id, through_id: input_id })
	[_, .. as older] => {
		for { turn_id, input_id, end_id } in older {
			if end_id <= accepted_through {
				return Some({ turn_id, input_id, through_id: end_id })
			}
		}
		None
	}
	[] => None
}

# Receipts that survive the new cut must not also appear in the summary.
summary_events : I64, Bool, List(Storage.SessionMessage) -> List(Conversation.Event)
summary_events = |input_id, active_cut, messages| messages.keep_if(
	|{ id, item }| id < input_id or !retain_receipt(active_cut, item),
).map(|row| row.item)

summary_prefix : Storage.Option(Storage.Checkpoint), List(Conversation.Event) -> Try(Conversation, Str)
summary_prefix = |checkpoint, events| {
	rounds = match checkpoint {
		Some(row) => row.rounds
		None => 0
	}
	prior = Conversation.restore(checkpoint_summary(checkpoint), rounds, events)?
	if !prior.calls.is_empty() {
		return Err("Compaction cut has pending tool calls")
	}
	Ok(prior)
}

expect {
	a = { call_id: "a", tool: Repl({ source: "1" }) }
	b = { ..a, call_id: "b" }
	prefix = [Call(1, a), Call(2, b), ToolResult({ call_event_id: 1, output: "one" })]
	complete = prefix.append(ToolResult({ call_event_id: 2, output: "two" }))
	checkpoint = Some({ turn_id: 3, through_id: 6, preserve_from: 1, summary: "earlier", rounds: 2 })
	summary_prefix(None, prefix).is_err() and
		summary_prefix(None, complete).map_ok(|prior| prior.round) == Ok(1) and
			summary_prefix(checkpoint, complete).map_ok(|prior| prior.round) == Ok(3) and
				summary_prefix(checkpoint, complete.append(Finished(Ok({})))).map_ok(|prior| prior.round) == Ok(0)
}

compaction_reasoning : Bool, [None, Some(Bool)] -> Bool
compaction_reasoning = |accepted, rejected| match rejected {
	Some(flag) => flag
	None => accepted
}

expect [False, True].all(|flag| compaction_reasoning(!flag, Some(flag)) == flag and compaction_reasoning(flag, None) == flag)

expect {
	latest = { turn_id: 13, input_id: 12, end_id: 15 }
	middle = { turn_id: 7, input_id: 6, end_id: 9 }
	older = { turn_id: 2, input_id: 1, end_id: 5 }
	closed_cut([latest], 0, 12) == Some({ turn_id: 13, input_id: 12, through_id: 12 }) and
		closed_cut([latest], 5, 15) == None and closed_cut([latest], 0, 11) == None and
			closed_cut([latest, middle, older], 0, 15) == Some({ turn_id: 7, input_id: 6, through_id: 9 }) and
				closed_cut([latest, middle, older], 0, 5) == Some({ turn_id: 2, input_id: 1, through_id: 5 }) and
					closed_cut([latest, middle, older], 0, 4) == None
}

expect {
	prior = Message({ role: User, content: "previous turn" })
	opening = Message({ role: User, content: "opening" })
	report = Message({ role: Worker, content: "report" })
	direct = Message({ role: Direct, content: "next turn" })
	result = ToolResult({ call_event_id: 4, output: "result" })
	rows = [{ id: 1, item: prior }, { id: 2, item: opening }, { id: 5, item: report }, { id: 6, item: direct }, { id: 7, item: result }]
	with_retention = summary_events(2, True, rows)
	without_retention = summary_events(2, False, rows)
	with_retention == [prior, result] and without_retention == [prior, opening, report, result]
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
