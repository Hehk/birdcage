import AgentSession
import AgentTurn
import OpenAI
import Storage

App := [].{
	State : { sessions : Dict(Str, AgentSession.State), more_routes : Bool }
	Submission : [Route(Str), Direct({ to : Str, content : Str })]
	Delivery : { to : Str, content : Str, via : [Chat, Direct, Create(I64), To(I64), Summary(Str)] }
	Opening : { id : I64, turn : AgentTurn.State, inbox : List(Storage.Incoming), more : Bool }
	Action : [
		Submit(Submission),
		Delivered(Str, Storage.Incoming),
		Loaded(Str, Opening),
		SessionAction(Str, AgentSession.Action),
		Interrupted(Str, Str),
	]
	Effect : [
		Deliver(Delivery),
		Load(Str),
		Launch(Str, AgentSession.Request, AgentSession.Job),
		Commit(Str, I64, AgentSession.Write),
		Report(Str, Str),
	]

	init : List(Str) -> (State, List(Effect))
	init = |pending| ({ sessions: Dict.empty(), more_routes: False }, pending.map(|id| Load(id)))

	update : State, Action -> (State, List(Effect))
	update = |state, action| match action {
		Submit(Route(content)) => (state, [Deliver({ to: Storage.router_session.id, content, via: Chat })])
		Submit(Direct({ to, content })) => (state, [Deliver({ to, content, via: Direct })])
		Delivered(id, message) => match state.sessions.get(id) {
			Err(_) => (state, [Load(id)])
			Ok(session) => apply(state, id, AgentSession.update(session, Received(message)))
		}
		Loaded(id, opening) => {
			parent = if id == Storage.router_session.id {
				{ ..state, more_routes: opening.more }
			} else {
				state
			}
			apply(parent, id, AgentSession.init(opening.id, opening.turn, opening.inbox))
		}
		SessionAction(id, event) => match state.sessions.get(id) {
			Err(_) => (state, [])
			Ok(session) => apply(state, id, AgentSession.update(session, event))
		}
		Interrupted(id, detail) => ({ ..state, sessions: state.sessions.remove(id) }, [Report(id, detail)])
	}
}

apply : App.State, Str, (AgentSession.State, List(AgentSession.Cmd)) -> (App.State, List(App.Effect))
apply = |state, id, (session, commands)| {
	turn = session.request.turn
	var $effects = []
	for command in commands {
		effect = match command {
			Send(To({ to, content })) => Deliver({ to, content, via: To(turn) })
			Send(Create({ to, content })) => Deliver({ to, content, via: Create(turn) })
			Send(Summary(content)) => Deliver({ to: Storage.router_session.id, content, via: Summary(id) })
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
	router = AgentTurn.init([], [Call(RouterCall("7-1"), call)])
	worker = AgentTurn.init([], [Message("review everything")])
	(initial, _) = App.init([])
	(routing, _) = App.update(initial, Loaded("router", { id: 7, turn: router, inbox: [], more: False }))
	(both, work) = App.update(routing, Loaded("w", { id: 8, turn: worker, inbox: [], more: False }))

	match (routing.sessions.get("router"), work) {
		(Ok(sender), [Launch("w", request, Model(_))]) => {
			send = To({ to: "w", content: "only the parser" })
			(sending, writes) = App.update(both, SessionAction("router", SendRequested(sender.request, send)))
			message = { id: 12, role: "user", content: "only the parser" }
			(delivered, immediate) = App.update(sending, Delivered("w", message))
			reply = SessionAction("w", ModelReplied(request, Ok([ToolCall(call)])))
			(stale, effects) = App.update(delivered, reply)
			(retrying, retry) = App.update(stale, SessionAction("w", Committed(Messages(["only the parser"]))))
			(late, duplicate) = App.update(retrying, reply)

			before_commit = sending == both and writes == [Deliver({ to: "w", content: "only the parser", via: To(7) })]
			isolated = immediate == [] and retrying.sessions.get("router") == Ok(sender)
			corrected = match retry {
				[Launch("w", next, Model(input))] => next != request and input == worker.conversation.input.append(OpenAI.message_item({ role: "user", content: "only the parser" }))
				_ => False
			}
			before_commit and isolated and effects == [Commit("w", 8, Attach([message]))] and corrected and late == retrying and duplicate == []
		}
		_ => False
	}
}

expect {
	call = { name: "repl", call_id: "report", arguments: "{}" }
	turn = AgentTurn.init([], [Call(WorkerCall(33), call)])
	(initial, loads) = App.init(["w"])
	(running, jobs) = App.update(initial, Loaded("w", { id: 20, turn, inbox: [], more: False }))
	match jobs {
		[Launch("w", request, Tool(_))] => {
			(_, summary) = App.update(running, SessionAction("w", SendRequested(request, Summary("tested"))))
			(_, wake) = App.update(running, Delivered("router", { id: 35, role: "worker", content: "tested" }))
			(_, invalid) = App.update(running, SessionAction("w", SendRequested({ ..request, turn: 19 }, Summary("late"))))
			loads == [Load("w")] and summary == [Deliver({ to: "router", via: Summary("w"), content: "tested" })] and wake == [Load("router")] and invalid == []
		}
		_ => False
	}
}

expect {
	(initial, _) = App.init([])
	turn = AgentTurn.init([], [Answer("done")])
	(opened, finish) = App.update(initial, Loaded("router", { id: 7, turn, inbox: [], more: True }))
	(closed, next) = App.update(opened, SessionAction("router", Committed(FinishSaved)))
	(stopped, errors) = App.update(opened, Interrupted("router", "disk full"))
	(_, retry) = App.update(stopped, Delivered("router", { id: 8, role: "user", content: "again" }))
	finish == [Commit("router", 7, Finish("done"))] and closed.sessions.is_empty() and next == [Load("router")] and
		errors == [Report("router", "disk full")] and retry == [Load("router")]
}
