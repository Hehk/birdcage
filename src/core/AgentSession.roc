import AgentTurn
import OpenAI
import Storage

AgentSession := [].{
	Request : { turn : I64, sequence : U64 }
	State : { request : Request, turn : AgentTurn.State, inbox : List(Storage.Incoming) }
	Send : [Create({ to : Str, content : Str }), To({ to : Str, content : Str }), Summary(Str)]
	Action : [
		Received(Storage.Incoming),
		SendRequested(Request, Send),
		ModelReplied(Request, Try(List(OpenAI.Reply), Str)),
		ToolCompleted(Request, Try(Str, Str)),
		Committed(AgentTurn.Action),
	]
	Job : [Model(List(OpenAI.InputItem)), Tool(AgentTurn.Call)]
	Write : [Attach(List(Storage.Incoming)), Accept(AgentTurn.Block), Save(AgentTurn.Call, Str), Finish(Str), Fail(Str)]
	Cmd : [Launch(Request, Job), Commit(Write), Send(Send), Stopped(Str), Closed]

	init : I64, AgentTurn.State, List(Storage.Incoming) -> (State, List(Cmd))
	init = |id, turn, inbox| advance({ request: { turn: id, sequence: 0 }, turn, inbox })

	update : State, Action -> (State, List(Cmd))
	update = |state, action| match action {
		Received(message) => ({ ..state, inbox: state.inbox.append(message) }, [])
		SendRequested(request, send) => match state.turn.phase {
			RunningTool(_) if request == state.request => (state, [Send(send)])
			_ => (state, [])
		}
		ModelReplied(request, result) if request == state.request => advance({ ..state, turn: AgentTurn.update(state.turn, ModelReplied(result)) })
		ToolCompleted(request, result) if request == state.request => advance({ ..state, turn: AgentTurn.update(state.turn, ToolCompleted(result)) })
		ModelReplied(_, _) | ToolCompleted(_, _) => (state, [])
		Committed(ack) => advance({ ..state, turn: AgentTurn.update(state.turn, ack) })
	}
}

advance : AgentSession.State -> (AgentSession.State, List(AgentSession.Cmd))
advance = |state| {
	var $turn = state.turn
	while True {
		current = { ..state, turn: $turn }
		match $turn.phase {
			CheckingMessages | CheckingAfterFailure(_) => {
				if !state.inbox.is_empty() {
					return ({ ..current, inbox: [] }, [Commit(Attach(state.inbox))])
				}
				$turn = AgentTurn.update($turn, Messages([]))
			}
			AwaitingModel => return launch(current, Model($turn.conversation.input))
			CommittingBlock(_) if !state.inbox.is_empty() => {
				$turn = AgentTurn.update($turn, Superseded)
			}
			CommittingBlock(block) => return (current, [Commit(Accept(block))])
			RunningTool(call) => return launch(current, Tool(call))
			CommittingResult(call, output) => return (current, [Commit(Save(call, output))])
			Finishing(text) => return (current, [Commit(Finish(text))])
			CommittingFailure(detail) => return (current, [Commit(Fail(detail))])
			LeaveOpen(detail) => return (current, [Stopped(detail)])
			Done => return (current, [Closed])
		}
	}
}

launch : AgentSession.State, AgentSession.Job -> (AgentSession.State, List(AgentSession.Cmd))
launch = |state, job| {
	request = { turn: state.request.turn, sequence: state.request.sequence + 1 }
	({ ..state, request }, [Launch(request, job)])
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { name: "repl", call_id: "b", arguments: "{}" }
	turn = AgentTurn.init([], [Message("start")])
	(ready, _) = AgentSession.init(8, turn, [])
	(proposed, writes) = AgentSession.update(ready, ModelReplied(ready.request, Ok([ToolCall(a), ToolCall(b)])))
	(first, run_a) = AgentSession.update(proposed, Committed(BlockAccepted([WorkerCall(9), WorkerCall(10)])))
	message = { id: 11, role: "user", content: "stop" }
	(interrupted, effects) = AgentSession.update(first, Received(message))
	(saving, save_a) = AgentSession.update(interrupted, ToolCompleted(first.request, Ok("one")))
	(second, run_b) = AgentSession.update(saving, Committed(ResultSaved))

	log = [Message("start"), Call(WorkerCall(9), a), Call(WorkerCall(10), b), ToolResult({ call_event_id: WorkerCall(9), output: "one" })]
	(resumed, restart) = AgentSession.init(8, AgentTurn.init([], log), [message])
	(saved, _) = AgentSession.update(resumed, ToolCompleted(resumed.request, Ok("two")))
	(_, attach) = AgentSession.update(saved, Committed(ResultSaved))

	match (writes, run_a, save_a, run_b, restart) {
		([Commit(Accept(_))], [Launch(_, Tool(left))], [Commit(Save(call, "one"))], [Launch(_, Tool(right))], [Launch(_, Tool(recovered))]) => {
			effects == [] and left == call and left.call_id == "a" and right.call_id == "b" and recovered == right and
				resumed.turn == second.turn and attach == [Commit(Attach([message]))]
		}
		_ => False
	}
}

expect {
	(ready, _) = AgentSession.init(42, AgentTurn.init([], []), [])
	failure = ModelReplied(ready.request, Err("offline"))
	(failing, write) = AgentSession.update(ready, failure)
	(_, done) = AgentSession.update(failing, Committed(FailureSaved))
	first = { id: 2, role: "user", content: "actually" }
	second = { id: 3, role: "user", content: "try again" }
	(one, _) = AgentSession.update(ready, Received(first))
	(two, _) = AgentSession.update(one, Received(second))
	(_, corrected) = AgentSession.update(two, failure)
	write == [Commit(Fail("offline"))] and done == [Closed] and corrected == [Commit(Attach([first, second]))]
}
