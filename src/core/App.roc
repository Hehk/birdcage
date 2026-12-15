import AgentSession
import Conversation
import OpenAI
import Storage

App := [].{
	State : { sessions : Dict(Str, AgentSession.State), more_routes : Bool }
	Submission : [Route(Str), Direct({ to : Str, content : Str })]
	Delivery(mailbox) : { to : Str, content : Str, via : [Chat, Direct, Create(I64, mailbox), To(I64, mailbox), Summary(Str, mailbox)] }
	Opening : { id : I64, conversation : Conversation, inbox : List(Storage.Incoming), more : Bool }
	Action(mailbox) : [
		Submit(Submission),
		SendRequested(Str, AgentSession.Request, AgentSession.Send, mailbox),
		DeliveryFinished(Delivery(mailbox), Try(Storage.Incoming, Str)),
		Loaded(Str, Opening),
		SessionAction(Str, AgentSession.Action),
		Interrupted(Str, Str),
	]
	Effect(mailbox) : [
		Deliver(Delivery(mailbox)),
		Send(mailbox, Try(Str, Str)),
		Load(Str),
		Launch(Str, AgentSession.Request, AgentSession.Job),
		Commit(Str, I64, AgentSession.Write),
		Report(Str, Str),
	]

	init : List(Str) -> (State, List(Effect(mailbox)))
	init = |pending| ({ sessions: Dict.empty(), more_routes: False }, pending.map(|id| Load(id)))

	update : State, Action(mailbox) -> (State, List(Effect(mailbox)))
	update = |state, action| match action {
		Submit(Route(content)) => (state, [Deliver({ to: Storage.router_session.id, content, via: Chat })])
		Submit(Direct({ to, content })) => (state, [Deliver({ to, content, via: Direct })])
		SendRequested(id, request, send, mailbox) => match state.sessions.get(id) {
			Ok(session) if AgentSession.can_send(session, request) => {
				delivery = match send {
					To({ to, content }) => { to, content, via: To(request.turn, mailbox) }
					Create({ to, content }) => { to, content, via: Create(request.turn, mailbox) }
					Summary(content) => { to: Storage.router_session.id, content, via: Summary(id, mailbox) }
				}
				(state, [Deliver(delivery)])
			}
			_ => (state, [Send(mailbox, Err("No pending send"))])
		}
		DeliveryFinished({ to, via, .. }, Err(detail)) => match via {
			Chat | Direct => (state, [Report(to, detail)])
			Create(_, mailbox) | To(_, mailbox) | Summary(_, mailbox) => (state, [Send(mailbox, Err(detail))])
		}
		DeliveryFinished({ to, via, .. }, Ok(message)) => {
			(next, effects) = match state.sessions.get(to) {
				Err(_) => (state, [Load(to)])
				Ok(session) => apply(state, to, AgentSession.update(session, Received(message)))
			}
			match via {
				Chat | Direct => (next, effects)
				Create(_, mailbox) | To(_, mailbox) => (next, effects.append(Send(mailbox, Ok(to))))
				Summary(_, mailbox) => (next, effects.append(Send(mailbox, Ok(message.id.to_str()))))
			}
		}
		Loaded(id, opening) => {
			parent = if id == Storage.router_session.id {
				{ ..state, more_routes: opening.more }
			} else {
				state
			}
			apply(parent, id, AgentSession.init(opening.id, opening.conversation, opening.inbox))
		}
		SessionAction(id, event) => match state.sessions.get(id) {
			Err(_) => (state, [])
			Ok(session) => apply(state, id, AgentSession.update(session, event))
		}
		Interrupted(id, detail) => ({ ..state, sessions: state.sessions.remove(id) }, [Report(id, detail)])
	}
}

apply : App.State, Str, (AgentSession.State, List(AgentSession.Cmd)) -> (App.State, List(App.Effect(mailbox)))
apply = |state, id, (session, commands)| {
	turn = session.request.turn
	var $effects = []
	for command in commands {
		effect = match command {
			Launch(request, job) => Launch(id, request, job)
			Commit(write) => Commit(id, turn, write)
			Stopped(detail) => return ({ ..state, sessions: state.sessions.remove(id) }, $effects.append(Report(id, detail)))
			Closed => {
				next = { ..state, sessions: state.sessions.remove(id) }
				if id == Storage.router_session.id and state.more_routes {
					return ({ ..next, more_routes: False }, $effects.append(Load(id)))
				}
				return (next, $effects)
			}
		}
		$effects = $effects.append(effect)
	}
	({ ..state, sessions: state.sessions.insert(id, session) }, $effects)
}

expect {
	call = { name: "repl", call_id: "assign", arguments: "{}" }
	router = Conversation.init([]).apply([Call(RouterCall("7-1"), call)]) ?? {
		crash "invalid router history"
	}
	worker = Conversation.init([{ role: "user", content: "review everything" }])
	(initial, _) = App.init([])
	(routing, _) = App.update(initial, Loaded("router", { id: 7, conversation: router, inbox: [], more: False }))
	(both, work) = App.update(routing, Loaded("w", { id: 8, conversation: worker, inbox: [], more: False }))

	match (routing.sessions.get("router"), work) {
		(Ok(sender), [Launch("w", request, Model(_))]) => {
			send = To({ to: "w", content: "only the parser" })
			(sending, writes) = App.update(both, SendRequested("router", sender.request, send, "router tool"))
			delivery = { to: "w", content: "only the parser", via: To(7, "router tool") }
			message = { id: 12, role: "user", content: "only the parser" }
			(unchanged, failed) = App.update(sending, DeliveryFinished(delivery, Err("queue full")))
			(delivered, immediate) = App.update(sending, DeliveryFinished(delivery, Ok(message)))
			reply = SessionAction("w", ModelReplied(request, Ok([ToolCall(call)])))
			(stale, effects) = App.update(delivered, reply)
			(retrying, retry) = App.update(stale, SessionAction("w", Committed(Messages(["only the parser"]))))
			(late, duplicate) = App.update(retrying, reply)

			before_commit = sending == both and writes == [Deliver(delivery)] and unchanged == both and failed == [Send("router tool", Err("queue full"))]
			isolated = immediate == [Send("router tool", Ok("w"))] and retrying.sessions.get("router") == Ok(sender)
			corrected = match retry {
				[Launch("w", next, Model(input))] => next != request and input == worker.input.append(OpenAI.message_item({ role: "user", content: "only the parser" }))
				_ => False
			}
			before_commit and isolated and effects == [Commit("w", 8, Attach([message]))] and corrected and late == retrying and duplicate == []
		}
		_ => False
	}
}

expect {
	call = { name: "repl", call_id: "report", arguments: "{}" }
	conversation = Conversation.init([]).apply([Call(WorkerCall(33), call)]) ?? {
		crash "invalid worker history"
	}
	(initial, loads) = App.init(["w"])
	(running, jobs) = App.update(initial, Loaded("w", { id: 20, conversation, inbox: [], more: False }))
	match jobs {
		[Launch("w", request, Tool(_))] => {
			(_, summary) = App.update(running, SendRequested("w", request, Summary("tested"), "worker tool"))
			delivery = { to: "router", via: Summary("w", "worker tool"), content: "tested" }
			(_, wake) = App.update(running, DeliveryFinished(delivery, Ok({ id: 35, role: "worker", content: "tested" })))
			(unchanged, failed) = App.update(running, DeliveryFinished(delivery, Err("disk full")))
			loads == [Load("w")] and summary == [Deliver(delivery)] and wake == [Load("router"), Send("worker tool", Ok("35"))] and
				unchanged == running and failed == [Send("worker tool", Err("disk full"))]
		}
		_ => False
	}
}

expect {
	call = { name: "repl", call_id: "report", arguments: "{}" }
	conversation = Conversation.init([]).apply([Call(WorkerCall(33), call)]) ?? {
		crash "invalid worker history"
	}
	(initial, _) = App.init([])
	(running, jobs) = App.update(initial, Loaded("w", { id: 20, conversation, inbox: [], more: False }))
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
	conversation = Conversation.init([]).apply([Answer("done")]) ?? {
		crash "invalid answer"
	}
	(opened, finish) = App.update(initial, Loaded("router", { id: 7, conversation, inbox: [], more: True }))
	(closed, next) = App.update(opened, SessionAction("router", Committed(FinishSaved)))
	(stopped, errors) = App.update(opened, Interrupted("router", "disk full"))
	chat = { to: "router", content: "again", via: Chat }
	(_, retry) = App.update(stopped, DeliveryFinished(chat, Ok({ id: 8, role: "user", content: "again" })))
	(_, rejected) = App.update(stopped, DeliveryFinished(chat, Err("busy")))
	finish == [Commit("router", 7, Finish("done"))] and closed.sessions.is_empty() and next == [Load("router")] and
		errors == [Report("router", "disk full")] and retry == [Load("router")] and rejected == [Report("router", "busy")]
}
