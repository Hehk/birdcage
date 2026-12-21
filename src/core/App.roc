import AgentSession
import Conversation

App := [].{
	router_session_id : Str
	router_session_id = "router"
	Incoming : { id : I64, message : Conversation.Message }

	State : { sessions : Dict(Str, AgentSession.State) }
	Submission : [Route(Str), Direct({ to : Str, content : Str })]
	Delivery(mailbox) : { to : Str, content : Str, via : [Chat, Direct, Create(I64, mailbox), To(I64, mailbox), Summary(Str, mailbox)] }
	Opening : { id : I64, conversation : Conversation, input_tokens : AgentSession.Tokens, follow_up : [None, InitialMetadata(Str)] }
	Action(mailbox) : [
		Submit(Submission),
		SendRequested(Str, AgentSession.Request, AgentSession.Send, mailbox),
		DeliveryFinished(Delivery(mailbox), Try(Incoming, Str)),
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

	init : List(Str) -> (State, List(Effect(mailbox)))
	init = |pending| ({ sessions: Dict.empty() }, pending.map(|id| Load(id)))

	update : State, Action(mailbox) -> (State, List(Effect(mailbox)))
	update = |state, action| match action {
		Submit(Route(content)) => (state, [Deliver({ to: router_session_id, content, via: Chat })])
		Submit(Direct({ to, content })) => (state, [Deliver({ to, content, via: Direct })])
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
		DeliveryFinished({ to, via, .. }, Err(detail)) => match via {
			Chat | Direct => (state, [Report(to, detail)])
			Create(_, mailbox) | To(_, mailbox) | Summary(_, mailbox) => (state, [Send(mailbox, Err(detail))])
		}
		DeliveryFinished({ to, via, .. }, Ok({ id, message })) => {
			(next, effects) = match state.sessions.get(to) {
				Err(_) => (state, [Load(to)])
				Ok(session) => apply(state, to, AgentSession.update(session, Received(message)))
			}
			match via {
				Chat | Direct => (next, effects)
				Create(_, mailbox) | To(_, mailbox) => (next, effects.prepend(Send(mailbox, Ok(to))))
				Summary(_, mailbox) => (next, effects.prepend(Send(mailbox, Ok(id.to_str()))))
			}
		}
		Loaded(id, opening) => {
			(next, effects) = apply(state, id, AgentSession.init(opening.id, opening.conversation, opening.input_tokens))
			match opening.follow_up {
				None => (next, effects)
				InitialMetadata(text) => (next, effects.append(GenerateMetadata(id, text)))
			}
		}
		SessionAction(id, event) => match state.sessions.get(id) {
			Err(_) => (state, [])
			Ok(session) => apply(state, id, AgentSession.update(session, event))
		}
		Interrupted(id, detail) => (remove(state, id), [Report(id, detail)])
	}

	remove : State, Str -> State
	remove = |state, id| { sessions: state.sessions.remove(id) }
}

apply : App.State, Str, (AgentSession.State, AgentSession.Cmd) -> (App.State, List(App.Effect(mailbox)))
apply = |state, id, (session, command)| {
	effects = match command {
		Keep => []
		Launch(job) => [Launch(id, session.request, job)]
		Commit(write) => [Commit(id, session.request.turn, write)]
		Stopped(detail) => return (App.remove(state, id), [Report(id, detail)])
		Closed => return (App.remove(state, id), [])
	}
	({ ..state, sessions: state.sessions.insert(id, session) }, effects)
}

expect {
	call = { call_id: "assign", tool: Repl({ source: "1" }) }
	router = Conversation.init([]).apply([Call(9, call)]) ?? {
		crash "invalid router history"
	}
	worker = Conversation.init([{ role: User, content: "review everything" }])
	(initial, _) = App.init([])
	(routing, _) = App.update(initial, Loaded("router", { id: 7, conversation: router, input_tokens: None, follow_up: None }))
	(both, work) = App.update(routing, Loaded("w", { id: 8, conversation: worker, input_tokens: None, follow_up: None }))

	match (routing.sessions.get("router"), work) {
		(Ok(sender), [Launch("w", request, Model(_))]) => {
			send = To({ to: "w", content: "only the parser" })
			(sending, writes) = App.update(both, SendRequested("router", sender.request, send, "router tool"))
			delivery = { to: "w", content: "only the parser", via: To(7, "router tool") }
			message = { id: 12, message: { role: User, content: "only the parser" } }
			(unchanged, failed) = App.update(sending, DeliveryFinished(delivery, Err("queue full")))
			(delivered, immediate) = App.update(sending, DeliveryFinished(delivery, Ok(message)))
			reply = SessionAction("w", ModelReplied(request, Ok({ replies: [ToolCall(call)], input_tokens: None, reasoning_omitted: False })))
			(retrying, retry) = App.update(delivered, reply)
			(late, duplicate) = App.update(retrying, reply)

			before_commit = sending == both and writes == [Deliver(delivery)] and unchanged == both and failed == [Send("router tool", Err("queue full"))]
			isolated = immediate == [Send("router tool", Ok("w"))] and retrying.sessions.get("router") == Ok(sender)
			corrected = match retry {
				[Launch("w", next, Model(conversation))] => next != request and conversation.history == worker.history.append(Message({ role: User, content: "only the parser" }))
				_ => False
			}
			before_commit and isolated and corrected and late == retrying and duplicate == []
		}
		_ => False
	}
}

expect {
	call = { call_id: "report", tool: Repl({ source: "1" }) }
	conversation = Conversation.init([]).apply([Call(33, call)]) ?? {
		crash "invalid worker history"
	}
	(initial, loads) = App.init(["w"])
	(running, jobs) = App.update(initial, Loaded("w", { id: 20, conversation, input_tokens: None, follow_up: None }))
	match jobs {
		[Launch("w", request, Tool(_))] => {
			(_, summary) = App.update(running, SendRequested("w", request, Summary("tested"), "worker tool"))
			delivery = { to: "router", via: Summary("w", "worker tool"), content: "tested" }
			(_, wake) = App.update(running, DeliveryFinished(delivery, Ok({ id: 35, message: { role: Worker, content: "tested" } })))
			(unchanged, failed) = App.update(running, DeliveryFinished(delivery, Err("disk full")))
			loads == [Load("w")] and summary == [Deliver(delivery)] and wake == [Send("worker tool", Ok("35")), Load("router")] and
				unchanged == running and failed == [Send("worker tool", Err("disk full"))]
		}
		_ => False
	}
}

expect {
	call = { call_id: "report", tool: Repl({ source: "1" }) }
	conversation = Conversation.init([]).apply([Call(33, call)]) ?? {
		crash "invalid worker history"
	}
	(initial, _) = App.init([])
	(running, jobs) = App.update(initial, Loaded("w", { id: 20, conversation, input_tokens: None, follow_up: None }))
	match jobs {
		[Launch("w", request, Tool(_))] => {
			send = SendRequested("w", request, Summary("late"), "old tool")
			(_, missing) = App.update(initial, send)
			(_, stale) = App.update(running, SendRequested("w", { ..request, sequence: 0 }, Summary("late"), "old tool"))
			(saving, _) = App.update(running, SessionAction("w", ToolCompleted(request, Ok("done"))))
			(_, finished) = App.update(saving, send)
			missing == [Send("old tool", Err("No pending send"))] and stale == missing and finished == missing
		}
		_ => False
	}
}

expect {
	(initial, _) = App.init([])
	delivery = { to: "w", via: Create(7, "router tool"), content: "review" }
	message = { id: 1, message: { role: User, content: "review" } }
	(delivered, receipt) = App.update(initial, DeliveryFinished(delivery, Ok(message)))
	conversation = Conversation.init([{ role: User, content: "review" }])
	(opened, jobs) = App.update(delivered, Loaded("w", { id: 2, conversation, input_tokens: None, follow_up: InitialMetadata("review") }))
	(interrupted, reports) = App.update(opened, Interrupted("w", "QueueFull"))
	(_, retry) = App.update(interrupted, DeliveryFinished({ ..delivery, via: Direct }, Ok({ ..message, id: 3 })))
	match (opened.sessions.get("w"), jobs) {
		(Ok(worker), [Launch("w", request, Model(input)), GenerateMetadata("w", "review")]) => {
			receipt == [Send("router tool", Ok("w")), Load("w")] and request == worker.request and input == conversation and
				reports == [Report("w", "QueueFull")] and retry == [Load("w")]
		}
		_ => False
	}
}

expect {
	(initial, _) = App.init([])
	conversation = Conversation.init([])
	(running, _) = App.update(initial, Loaded("router", { id: 7, conversation, input_tokens: None, follow_up: None }))
	router = running.sessions.get("router") ?? {
		crash "missing router"
	}
	completion = { replies: [Assistant("done", Unspecified)], input_tokens: None, reasoning_omitted: True }
	(opened, finish) = App.update(running, SessionAction("router", ModelReplied(router.request, Ok(completion))))
	(closed, next) = App.update(opened, SessionAction("router", Committed(BlockAccepted([]))))
	(stopped, errors) = App.update(opened, Interrupted("router", "disk full"))
	chat = { to: "router", content: "again", via: Chat }
	(_, retry) = App.update(stopped, DeliveryFinished(chat, Ok({ id: 8, message: { role: User, content: "again" } })))
	(_, rejected) = App.update(stopped, DeliveryFinished(chat, Err("busy")))
	finish == [Commit("router", 7, Accept(completion))] and closed == initial and next == [] and
		stopped == initial and errors == [Report("router", "disk full")] and retry == [Load("router")] and rejected == [Report("router", "busy")]
}
