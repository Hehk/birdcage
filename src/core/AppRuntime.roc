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
	{ id, input_id, first_turn_id, auto_title } = storage.open_turn!(session)?
	checkpoint = storage.checkpoint!(session)?
	messages = history!(storage, session, checkpoint, last_event_id)?
	round = match checkpoint {
		Some(row) if row.turn_id == id => storage.covered_tool_rounds!(id, row.through_id)?
		_ => 0
	}
	input_tokens = match storage.accepted_input!(session, id)? {
		Some(input) => input.input_tokens
		None => None
	}
	{ opening, events } = conversation_input(input_id, messages).map_err(|detail| DecodeFailed(detail))?
	conversation = Conversation.restore(checkpoint_summary(checkpoint), round, events).map_err(|detail| DecodeFailed(detail))?
	Ok({ id, opening, conversation, first_turn_id, auto_title, input_tokens })
}

last_event_id : I64
last_event_id = 9223372036854775807

checkpoint_end = |checkpoint| match checkpoint {
	Some(row) => row.through_id
	None => 0
}

checkpoint_summary = |checkpoint| match checkpoint {
	Some(row) => Some(row.summary)
	None => None
}

history! = |storage, session, checkpoint, through_id| {
	suffix = storage.history!(session, checkpoint_end(checkpoint), through_id)?
	match checkpoint {
		None => Ok(suffix)
		Some(row) => {
			receipts = storage.receipts!(session, row.preserve_from, row.through_id)?
			retained = receipts.keep_if(|message| retain_receipt(row.keep_receipts, message.item))
			Ok(retained.concat(suffix))
		}
	}
}

retain_receipt : Bool, Conversation.Event -> Bool
retain_receipt = |keep_receipts, item| match item {
	Message({ role: Direct, .. }) => True
	Message({ role: User, .. }) | Message({ role: Worker, .. }) => keep_receipts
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
	SaveContext({ turn_id, through_id, summary, keep_receipts }) => {
		_ = storage.record!(ContextCompacted({ session_id: session, turn_id, through_id, summary, keep_receipts }))?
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
		# The owner discards replies interrupted by a new receipt before accepting them.
		through_id = storage.last_non_direct_message!(session)?
		accepted = InputAccepted({ through_id, input_tokens, reasoning_omitted })
		match storage.append_events!(session, turn, changes.prepend(accepted))? {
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
	history = summary_history(input.summary, input.events)?
	summary = Compaction.summarize!(key, format(history), compaction_reasoning(input.reasoning_omitted, rejected_omitted))?
	{ turn_id, through_id, keep_receipts, .. } = input.cut
	Ok(Some({ turn_id, through_id, summary, keep_receipts }))
}

Cut : { turn_id : I64, input_id : I64, through_id : I64, keep_receipts : Bool }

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
	cut = if input.end_id == None and input.saw_tool_results {
		{ turn_id: input.turn_id, input_id: input.input_id, through_id: input.through_id, keep_receipts: True }
	} else {
		match closed_cut!(storage, session, after_id, input.through_id)? {
			Some(row) => row
			None => return Ok(None)
		}
	}
	messages = history!(storage, session, checkpoint, cut.through_id)?
	events = summary_events(cut, messages)
	if events.is_empty() {
		return Ok(None)
	}
	Ok(Some({ cut, summary: checkpoint_summary(checkpoint), events, reasoning_omitted: input.reasoning_omitted }))
}

closed_cut! = |storage, session, after_id, fit_through| {
	recent = storage.closed_turns!(session, 0, last_event_id, 2)?
	match closed_boundary(recent, after_id, fit_through) {
		Opening(cut) => Ok(Some(cut))
		Before(through_id) => match storage.closed_turns!(session, after_id, through_id, 1)? {
			[{ turn_id, input_id, end_id }] => Ok(Some({ turn_id, input_id, through_id: end_id, keep_receipts: False }))
			_ => Ok(None)
		}
		None => Ok(None)
	}
}

closed_boundary : List(Storage.ClosedTurn), I64, I64 -> [None, Opening(Cut), Before(I64)]
closed_boundary = |recent, after_id, fit_through| match recent {
	[{ turn_id, input_id, .. }] if input_id > after_id and input_id <= fit_through =>
		Opening({ turn_id, input_id, through_id: input_id, keep_receipts: False })
	[{ end_id, .. }, _, ..] => {
		through_id = if fit_through < end_id {
			fit_through
		} else {
			end_id - 1
		}
		Before(through_id)
	}
	_ => None
}

# Receipts that survive the new cut must not also appear in the summary.
summary_events : Cut, List(Storage.SessionMessage) -> List(Conversation.Event)
summary_events = |cut, messages| messages.keep_if(
	|{ id, item }| id < cut.input_id or !retain_receipt(cut.keep_receipts, item),
).map(|row| row.item)

summary_history : [None, Some(Str)], List(Conversation.Event) -> Try(List(Conversation.Item), Str)
summary_history = |summary, events| {
	prior = Conversation.restore(summary, 0, events)?
	if !prior.calls.is_empty() {
		return Err("Compaction cut has pending tool calls")
	}
	Ok(prior.history)
}

expect {
	a = { call_id: "a", tool: Repl({ source: "1" }) }
	b = { ..a, call_id: "b" }
	prefix = [Call(1, a), Call(2, b), ToolResult({ call_event_id: 1, output: "one" })]
	complete = prefix.append(ToolResult({ call_event_id: 2, output: "two" }))
	summary_history(None, prefix).is_err() and summary_history(None, complete).is_ok()
}

compaction_reasoning : Bool, [None, Some(Bool)] -> Bool
compaction_reasoning = |accepted, rejected| match rejected {
	Some(flag) => flag
	None => accepted
}

expect [False, True].all(|flag| compaction_reasoning(!flag, Some(flag)) == flag and compaction_reasoning(flag, None) == flag)

expect {
	latest = { turn_id: 7, input_id: 6, end_id: 12 }
	older = { turn_id: 2, input_id: 1, end_id: 5 }
	closed_boundary([latest], 0, 6) == Opening({ turn_id: 7, input_id: 6, through_id: 6, keep_receipts: False }) and
		closed_boundary([latest], 6, 20) == None and closed_boundary([latest], 0, 5) == None and
			closed_boundary([latest, older], 0, 20) == Before(11) and closed_boundary([latest, older], 0, 5) == Before(5)
}

expect {
	prior = Message({ role: User, content: "previous turn" })
	opening = Message({ role: User, content: "opening" })
	report = Message({ role: Worker, content: "report" })
	direct = Message({ role: Direct, content: "next turn" })
	result = ToolResult({ call_event_id: 4, output: "result" })
	rows = [{ id: 1, item: prior }, { id: 2, item: opening }, { id: 5, item: report }, { id: 6, item: direct }, { id: 7, item: result }]
	cut = { turn_id: 3, input_id: 2, through_id: 7, keep_receipts: True }
	with_retention = summary_events(cut, rows)
	without_retention = summary_events({ ..cut, keep_receipts: False }, rows)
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
