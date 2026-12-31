import AgentSession
import Conversation
import events.Sync
import events.SessionEvent

App := [].{
	router_session_id : Str
	router_session_id = "router"

	# Parked work is still unresolved, but a load was already requested or attempted.
	State : { sessions : Dict(Str, AgentSession.State), work : Dict(Str, [Ready, Parked]), deleted : Dict(Str, {}), activation : U64 }
	Delivery(mailbox) : { to : Str, content : Str, via : [Create(I64, mailbox), To(I64, mailbox), Summary(Str, mailbox)] }
	Opening : { id : I64, conversation : Conversation, follow_up : [None, InitialMetadata(Str)] }
	Action(mailbox) : [
		SendRequested(Str, AgentSession.Request, AgentSession.Send, mailbox),
		DeliveryFinished(Delivery(mailbox), Try(I64, Str)),
		Loaded(Str, Opening),
		SessionAction(Str, AgentSession.Action),
		Interrupted(Str, Str),
	]
	Effect(mailbox) : [
		Deliver(Delivery(mailbox)),
		Send(mailbox, Try(Str, Str)),
		Load(Str),
		Launch(Str, AgentSession.Request, AgentSession.Job),
		GenerateMetadata(Str, Str),
		Commit(Str, I64, AgentSession.Write),
		Report(Str, Str),
	]

	init : () -> State
	init = || { sessions: Dict.empty(), work: Dict.empty(), deleted: Dict.empty(), activation: 0 }

	replay : State, List(Sync.Entry) -> State
	replay = |state, entries| entries.fold(state, |next, { event, .. }| replay_event(next, event))

	caught_up : State -> (State, List(Effect(mailbox)))
	caught_up = |state| {
		var $work = state.work
		var $loads = []
		for (id, status) in state.work.to_list() {
			if status == Ready and !state.sessions.contains(id) {
				$loads = $loads.append(Load(id))
				$work = $work.insert(id, Parked)
			}
		}
		({ ..state, work: $work }, $loads)
	}

	update : State, Action(mailbox) -> (State, List(Effect(mailbox)))
	update = |state, action| match action {
		SendRequested(id, request, send, mailbox) => match state.sessions.get(id) {
			Ok(session) if AgentSession.can_send(session, request) => {
				delivery = match send {
					To({ to, content }) => { to, content, via: To(request.turn, mailbox) }
					Create({ to, content }) => { to, content, via: Create(request.turn, mailbox) }
					Summary(content) => { to: router_session_id, content, via: Summary(id, mailbox) }
				}
				(state, [Deliver(delivery)])
			}
			_ => (state, [Send(mailbox, Err("No pending send"))])
		}
		DeliveryFinished({ via, .. }, Err(detail)) => match via {
			Create(_, mailbox) | To(_, mailbox) | Summary(_, mailbox) => (state, [Send(mailbox, Err(detail))])
		}
		DeliveryFinished({ to, via, .. }, Ok(id)) => match via {
			Create(_, mailbox) | To(_, mailbox) => (state, [Send(mailbox, Ok(to))])
			Summary(_, mailbox) => (state, [Send(mailbox, Ok(id.to_str()))])
		}
		Loaded(id, opening) if state.work.contains(id) and !state.sessions.contains(id) => {
			activation = state.activation + 1
			loading = { ..state, activation, work: state.work.insert(id, Parked) }
			(next, effects) = apply(loading, id, AgentSession.init(opening.id, activation, opening.conversation))
			match opening.follow_up {
				None => (next, effects)
				InitialMetadata(text) => (next, effects.append(GenerateMetadata(id, text)))
			}
		}
		Loaded(_, _) => (state, [])
		SessionAction(id, event) => match state.sessions.get(id) {
			Err(_) => (state, [])
			Ok(session) => apply(state, id, AgentSession.update(session, event))
		}
		Interrupted(id, detail) => (park(state, id), [Report(id, detail)])
	}

	retry_submission : State, Str -> List(Effect(mailbox))
	retry_submission = |state, id| if state.work.get(id) == Ok(Parked) and !state.sessions.contains(id) {
		[Load(id)]
	} else {
		[]
	}
}

replay_event = |state, event| match event {
	UserReceived({ session_id, content, .. }) | InstructionReceived({ session_id, content, .. }) =>
		receive(state, session_id, { role: User, content })
	ReportReceived(report) => receive(state, report.session_id, { role: Worker, content: Conversation.report_text(report) })
	TurnSucceeded({ session_id, .. }) | TurnFailed({ session_id, .. }) =>
		{ ..state, sessions: state.sessions.remove(session_id), work: state.work.remove(session_id) }
	SessionDeleted({ session_id }) =>
		{ ..state, sessions: state.sessions.remove(session_id), work: state.work.remove(session_id), deleted: state.deleted.insert(session_id, {}) }
	_ => state
}

receive = |state, id, message| if state.deleted.contains(id) {
	state
} else {
	match state.sessions.get(id) {
		Err(_) => { ..state, work: state.work.insert(id, Ready) }
		Ok(session) => {
			(next, _) = AgentSession.update(session, Received(message))
			{ ..state, sessions: state.sessions.insert(id, next) }
		}
	}
}

park = |state, id| {
	work = if state.work.contains(id) {
		state.work.insert(id, Parked)
	} else {
		state.work
	}
	{ ..state, work, sessions: state.sessions.remove(id) }
}

apply : App.State, Str, (AgentSession.State, AgentSession.Cmd) -> (App.State, List(App.Effect(mailbox)))
apply = |state, id, (session, command)| {
	effects = match command {
		Keep => []
		Launch(job) => [Launch(id, session.request, job)]
		Commit(write) => [Commit(id, session.request.turn, write)]
		Stopped(detail) => return (park(state, id), [Report(id, detail)])
		Closed => return (park(state, id), [])
	}
	({ ..state, sessions: state.sessions.insert(id, session) }, effects)
}

entry : I64, SessionEvent.Event -> Sync.Entry
entry = |event_id, event| { event_id, event, event_key: None, created_at: None, version: SessionEvent.version }

user = |session_id| UserReceived({ session_id, content: "start", client_message_id: None })

instruction = |session_id| InstructionReceived({ session_id, content: "only the parser", source: 1, client_message_id: None })

opening = { id: 20, conversation: Conversation.init([{ role: User, content: "start" }]), follow_up: None }

expect {
	first = App.replay(
		App.init(),
		[
			entry(1, DirectSubmitted({ session_id: "router", to: "w", content: "context", client_message_id: None })),
			entry(2, user("finished")),
			entry(3, TurnStarted({ session_id: "finished", input_id: 2 })),
			entry(4, user("failed")),
			entry(5, TurnStarted({ session_id: "failed", input_id: 4 })),
			entry(6, user("deleted")),
			entry(7, instruction("w")),
		],
	)
	last = App.replay(
		first,
		[
			entry(8, TurnSucceeded({ session_id: "finished", turn_id: 3, parent_id: 3, input_id: 2 })),
			entry(9, TurnFailed({ session_id: "failed", turn_id: 5, parent_id: 5, input_id: 4, detail: "failed" })),
			entry(10, SessionDeleted({ session_id: "deleted" })),
			entry(11, user("deleted")),
		],
	)
	(tip, loads) = App.caught_up(last)
	(_, repeat) = App.caught_up(App.replay(tip, [entry(20, TurnStarted({ session_id: "w", input_id: 7 }))]))
	[
		App.retry_submission(last, "w") == [],
		loads == [Load("w")],
		repeat == [],
		["finished", "failed", "deleted", "router"].all(|id| App.retry_submission(tip, id) == []),
	].all(|check| check)
}

expect {
	(finished, before) = App.caught_up(
		App.replay(
			App.init(),
			[
				entry(1, user("w")),
				entry(2, TurnStarted({ session_id: "w", input_id: 1 })),
				entry(3, instruction("w")),
				entry(4, TurnSucceeded({ session_id: "w", turn_id: 2, parent_id: 2, input_id: 1 })),
			],
		),
	)
	(tip, after) = App.caught_up(App.replay(finished, [entry(5, user("w"))]))
	(_, repeat) = App.caught_up(tip)
	(before, after, repeat) == ([], [Load("w")], [])
}

worker_tip = App.caught_up(App.replay(App.init(), [entry(1, user("w"))])).0

expect {
	(running, _) = App.update(worker_tip, Loaded("w", opening))
	to = { to: "w", content: "only the parser", via: To(9, "router tool") }
	summary = { to: "router", content: "done", via: Summary("w", "worker tool") }
	[
		App.update(running, DeliveryFinished(to, Ok(21))) == (running, [Send("router tool", Ok("w"))]),
		App.update(running, DeliveryFinished(summary, Ok(22))) == (running, [Send("worker tool", Ok("22"))]),
		App.update(running, DeliveryFinished(summary, Err("disk full"))) == (running, [Send("worker tool", Err("disk full"))]),
	].all(|check| check)
}

expect {
	(running, _) = App.update(worker_tip, Loaded("w", opening))
	(updated, loads) = App.caught_up(
		App.replay(
			running,
			[
				entry(21, instruction("w")),
				entry(22, ReportReceived({ session_id: "w", worker_id: "peer", summary: "tested" })),
			],
		),
	)
	worker = running.sessions.get("w") ?? {
		crash "worker did not load"
	}
	reply = SessionAction("w", ModelReplied(worker.request, Ok([Assistant("stale", Unspecified)])))
	(retrying, retry) = App.update(updated, reply)
	(late, effects) = App.update(retrying, reply)
	corrected = match retry {
		[Launch("w", request, Model(conversation))] => request != worker.request and conversation.history == [
			Message({ role: User, content: "start" }),
			Message({ role: User, content: "only the parser" }),
			Message({ role: Worker, content: "{\"session_id\":\"peer\",\"summary\":\"tested\"}" }),
		]
		_ => False
	}
	loads == [] and corrected and (late, effects) == (retrying, [])
}

expect {
	(running, _) = App.update(worker_tip, Loaded("w", opening))
	(interrupted, reports) = App.update(running, Interrupted("w", "QueueFull"))
	(parked, automatic) = App.caught_up(App.replay(interrupted, [entry(20, TurnStarted({ session_id: "w", input_id: 1 }))]))
	(_, new_input) = App.caught_up(App.replay(parked, [entry(21, user("w"))]))
	[
		reports == [Report("w", "QueueFull")],
		automatic == [],
		new_input == [Load("w")],
		App.retry_submission(running, "w") == [],
		App.retry_submission(parked, "w") == [Load("w")],
	].all(|check| check)
}

expect {
	call = { call_id: "report", tool: Repl({ source: "1" }) }
	conversation = opening.conversation.apply([Call(33, call)]) ?? {
		crash "invalid worker history"
	}
	load = Loaded("w", { ..opening, conversation })
	(running, _) = App.update(worker_tip, load)
	(interrupted, _) = App.update(running, Interrupted("w", "QueueFull"))
	(reopened, _) = App.update(interrupted, load)
	old = running.sessions.get("w") ?? {
		crash "worker did not load"
	}
	completion = SessionAction("w", ToolCompleted(old.request, Ok("done")))
	(late, effects) = App.update(reopened, completion)
	(_, denied) = App.update(reopened, SendRequested("w", old.request, Summary("late"), "old tool"))
	current = reopened.sessions.get("w") ?? {
		crash "worker did not reopen"
	}
	(_, send) = App.update(reopened, SendRequested("w", current.request, Summary("done"), "tool"))
	(_, accepted) = App.update(reopened, SessionAction("w", ToolCompleted(current.request, Ok("done"))))
	delivery = { to: "router", content: "done", via: Summary("w", "tool") }
	[
		(late, effects) == (reopened, []),
		denied == [Send("old tool", Err("No pending send"))],
		send == [Deliver(delivery)],
		accepted == [Commit("w", 20, Save({ event_id: 33, call }, "done"))],
	].all(|check| check)
}

expect {
	(running, launched) = App.update(worker_tip, Loaded("w", opening))
	match launched {
		[Launch("w", request, Model(_))] => {
			reply = SessionAction("w", ModelReplied(request, Ok([Assistant("done", FinalAnswer)])))
			(_, live) = App.update(running, reply)
			deleted = App.replay(running, [entry(21, SessionDeleted({ session_id: "w" }))])
			[
				live == [Commit("w", 20, Accept([Assistant("done", FinalAnswer)]))],
				App.update(deleted, reply) == (deleted, []),
				App.retry_submission(deleted, "w") == [],
			].all(|check| check)
		}
		_ => False
	}
}
