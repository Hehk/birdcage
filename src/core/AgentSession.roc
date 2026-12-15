import Conversation
import OpenAI
import Storage

AgentSession := [].{
	Request : { turn : I64, sequence : U64 }
	State : { request : Request, conversation : Conversation, inbox : List(Storage.Incoming), phase : Phase }
	Phase : [AwaitingModel, RunningTool(Storage.PendingCall), Committing(Write), Done]
	Send : [Create({ to : Str, content : Str }), To({ to : Str, content : Str }), Summary(Str)]
	Action : [
		Received(Storage.Incoming),
		ModelReplied(Request, Try(List(OpenAI.Reply), Str)),
		ToolCompleted(Request, Try(Str, Str)),
		Committed(Ack),
	]
	Job : [Model(List(OpenAI.InputItem)), Tool(Storage.PendingCall)]
	Write : [Attach(List(Storage.Incoming)), Accept(Conversation.Block), Save(Storage.PendingCall, Str), Finish(Str), Fail(Str)]
	Ack : [Messages(List(Str)), BlockAccepted(List(Storage.CallId)), ResultSaved, FinishSaved, FailureSaved]
	Cmd : [Launch(Request, Job), Commit(Write), Stopped(Str), Closed]

	round_limit : U64
	round_limit = 64

	init : I64, Conversation, List(Storage.Incoming) -> (State, List(Cmd))
	init = |id, conversation, inbox| resume({ turn: id, sequence: 0 }, conversation, inbox)

	can_send : State, Request -> Bool
	can_send = |state, request| match state.phase {
		RunningTool(_) => request == state.request
		_ => False
	}

	update : State, Action -> (State, List(Cmd))
	update = |state, action| match (state.phase, action) {
		(Done, _) => (state, [])
		(_, Received(message)) => ({ ..state, inbox: state.inbox.append(message) }, [])
		(AwaitingModel, ModelReplied(request, response)) if request == state.request => {
			if !state.inbox.is_empty() {
				return attach(state)
			}
			match Conversation.block(state.conversation.round + 1, response) {
				Ok(block) => commit(state, Accept(block))
				Err(detail) => commit(state, Fail(detail))
			}
		}
		(RunningTool(call), ToolCompleted(request, result)) if request == state.request => match result {
			Ok(output) => commit(state, Save(call, output))
			Err(detail) => stop(state, detail)
		}
		(_, ModelReplied(_, _)) | (_, ToolCompleted(_, _)) => (state, [])
		(Committing(Attach(_)), Committed(Messages(texts))) => committed(state, texts.map(|text| Message(text)))
		(Committing(Accept(block)), Committed(BlockAccepted(ids))) => match Conversation.committed_events(block, ids) {
			Ok(events) => committed(state, events)
			Err(detail) => stop(state, detail)
		}
		(Committing(Save(call, output)), Committed(ResultSaved)) => committed(state, [ToolResult({ call_event_id: call.event_id, output })])
		(Committing(Finish(_)), Committed(FinishSaved)) | (Committing(Fail(_)), Committed(FailureSaved)) => ({ ..state, phase: Done }, [Closed])
		(_, Committed(_)) => stop(state, "Unexpected commit acknowledgement")
	}
}

committed : AgentSession.State, List(Storage.TurnEvent) -> (AgentSession.State, List(AgentSession.Cmd))
committed = |state, events| match state.conversation.apply(events) {
	Ok(conversation) => resume(state.request, conversation, state.inbox)
	Err(detail) => stop(state, detail)
}

# Recovery and successful writes pick the next job from the same committed history.
resume : AgentSession.Request, Conversation, List(Storage.Incoming) -> (AgentSession.State, List(AgentSession.Cmd))
resume = |request, conversation, inbox| {
	current = { request, conversation, inbox }
	next = { turn: request.turn, sequence: request.sequence + 1 }
	match (conversation.calls, inbox, conversation.answer) {
		([call, ..], _, _) => ({ request: next, conversation, inbox, phase: RunningTool(call) }, [Launch(next, Tool(call))])
		([], [_, ..], _) => attach(current)
		([], [], Answer(text)) => commit(current, Finish(text))
		([], [], Pending) if conversation.round >= AgentSession.round_limit => commit(current, Fail("Agent turn round limit reached"))
		([], [], Pending) => ({ request: next, conversation, inbox, phase: AwaitingModel }, [Launch(next, Model(conversation.input))])
	}
}

attach = |state| commit({ ..state, inbox: [] }, Attach(state.inbox))

commit = |{ request, conversation, inbox, .. }, write| ({ request, conversation, inbox, phase: Committing(write) }, [Commit(write)])

stop = |state, detail| ({ ..state, phase: Done }, [Stopped(detail)])

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	opening = { role: "user", content: "start" }
	(ready, _) = AgentSession.init(8, Conversation.init([opening]), [])
	message = { id: 11, role: "user", content: "stop" }
	(interrupted, immediate) = AgentSession.update(ready, Received(message))
	(attaching, writes) = AgentSession.update(interrupted, ModelReplied(ready.request, Ok([ToolCall(call)])))
	(retry, work) = AgentSession.update(attaching, Committed(Messages(["stop"])))
	input = [OpenAI.message_item(opening), OpenAI.message_item({ role: "user", content: "stop" })]
	immediate == [] and writes == [Commit(Attach([message]))] and attaching.conversation == ready.conversation and
		work == [Launch(retry.request, Model(input))] and retry.request != ready.request
}

expect {
	first = { id: 11, role: "user", content: "first" }
	second = { id: 12, role: "user", content: "second" }
	(attaching, writes) = AgentSession.init(8, Conversation.init([]), [first])
	(waiting, immediate) = AgentSession.update(attaching, Received(second))
	(more, follow_up) = AgentSession.update(waiting, Committed(Messages(["first"])))
	(ready, work) = AgentSession.update(more, Committed(Messages(["second"])))
	input = [OpenAI.message_item({ role: "user", content: "first" }), OpenAI.message_item({ role: "user", content: "second" })]
	writes == [Commit(Attach([first]))] and immediate == [] and follow_up == [Commit(Attach([second]))] and work == [Launch(ready.request, Model(input))]
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { name: "repl", call_id: "b", arguments: "{}" }
	first = { name: "repl", call_id: "a", arguments: "{}", event_id: WorkerCall(10) }
	second = { name: "repl", call_id: "b", arguments: "{}", event_id: WorkerCall(11) }
	replies : List(OpenAI.Reply)
	replies = [Text("Checking"), ToolCall(a), ToolCall(b)]
	(initial, _) = AgentSession.init(8, Conversation.init([]), [])
	(proposed, writes) = AgentSession.update(initial, ModelReplied(initial.request, Ok(replies)))
	(calling_a, run_a) = AgentSession.update(proposed, Committed(BlockAccepted([WorkerCall(10), WorkerCall(11)])))
	message = { id: 12, role: "user", content: "stop" }
	(interrupted, effects) = AgentSession.update(calling_a, Received(message))
	(saving, save_a) = AgentSession.update(interrupted, ToolCompleted(calling_a.request, Ok("one")))
	(calling_b, run_b) = AgentSession.update(saving, Committed(ResultSaved))

	log = [Assistant("Checking"), Call(WorkerCall(10), a), Call(WorkerCall(11), b), ToolResult({ call_event_id: WorkerCall(10), output: "one" })]
	match Conversation.init([]).apply(log) {
		Err(_) => False
		Ok(history) => {
			(resumed, restart) = AgentSession.init(8, history, [message])
			(saved, save_b) = AgentSession.update(resumed, ToolCompleted(resumed.request, Ok("two")))
			(completed, attachment) = AgentSession.update(saved, Committed(ResultSaved))
			input = replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "one")).append(OpenAI.tool_output("b", "two"))
			accepted = proposed.conversation == initial.conversation and writes == [Commit(Accept({ round: 1, replies, items: [Assistant("Checking"), Call(a), Call(b)] }))]
			ordered = run_a == [Launch(calling_a.request, Tool(first))] and effects == [] and save_a == [Commit(Save(first, "one"))] and saving.conversation == calling_a.conversation and run_b == [Launch(calling_b.request, Tool(second))]
			recovered = resumed.conversation == calling_b.conversation and restart == [Launch(resumed.request, Tool(second))] and save_b == [Commit(Save(second, "two"))]
			accepted and ordered and recovered and completed.conversation.input == input and attachment == [Commit(Attach([message]))]
		}
	}
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	(ready, _) = AgentSession.init(8, Conversation.init([]), [])
	reply = ModelReplied(ready.request, Ok([ToolCall(call)]))
	(proposed, _) = AgentSession.update(ready, reply)
	(duplicate, writes) = AgentSession.update(proposed, reply)
	(calling, _) = AgentSession.update(proposed, Committed(BlockAccepted([WorkerCall(10)])))
	(stale, early) = AgentSession.update(calling, ToolCompleted(ready.request, Ok("wrong")))
	result = ToolCompleted(calling.request, Ok("right"))
	(saving, _) = AgentSession.update(calling, result)
	(again, late) = AgentSession.update(saving, result)
	duplicate == proposed and writes == [] and stale == calling and early == [] and again == saving and late == []
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	match Conversation.init([]).apply([Call(WorkerCall(10), call)]) {
		Err(_) => False
		Ok(history) => {
			(calling, _) = AgentSession.init(8, history, [])
			(interrupted, commands) = AgentSession.update(calling, ToolCompleted(calling.request, Err("journal unavailable")))
			commands == [Stopped("journal unavailable")] and interrupted.conversation == history
		}
	}
}

expect {
	(initial, _) = AgentSession.init(42, Conversation.init([]), [])
	failure = ModelReplied(initial.request, Err("offline"))
	(failing, write) = AgentSession.update(initial, failure)
	(_, done) = AgentSession.update(failing, Committed(FailureSaved))
	first = { id: 2, role: "user", content: "actually" }
	second = { id: 3, role: "user", content: "try again" }
	(one, _) = AgentSession.update(initial, Received(first))
	(two, _) = AgentSession.update(one, Received(second))
	(attaching, corrected) = AgentSession.update(two, failure)
	(retry, work) = AgentSession.update(attaching, Committed(Messages(["actually", "try again"])))
	input = [OpenAI.message_item({ role: "user", content: "actually" }), OpenAI.message_item({ role: "user", content: "try again" })]
	write == [Commit(Fail("offline"))] and done == [Closed] and corrected == [Commit(Attach([first, second]))] and work == [Launch(retry.request, Model(input))]
}

expect {
	replies : List(OpenAI.Reply)
	replies = [Text("all"), Text(" done")]
	(initial, _) = AgentSession.init(5, Conversation.init([]), [])
	(proposed, writes) = AgentSession.update(initial, ModelReplied(initial.request, Ok(replies)))
	(answered, finish) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	(_, closed) = AgentSession.update(answered, Committed(FinishSaved))
	writes == [Commit(Accept({ round: 1, replies, items: [Answer("all"), Answer(" done")] }))] and
		Ok(answered.conversation) == Conversation.init([]).apply([Answer("all"), Answer(" done")]) and finish == [Commit(Finish("all done"))] and closed == [Closed]
}

expect {
	message = { id: 7, role: "user", content: "more" }
	match Conversation.init([]).apply([Answer("old")]) {
		Err(_) => False
		Ok(history) => {
			(attaching, writes) = AgentSession.init(5, history, [message])
			(retry, work) = AgentSession.update(attaching, Committed(Messages(["more"])))
			input = [OpenAI.replay_item(Text("old")), OpenAI.message_item({ role: "user", content: "more" })]
			writes == [Commit(Attach([message]))] and work == [Launch(retry.request, Model(input))]
		}
	}
}

expect {
	reasoning : OpenAI.ReasoningItem
	reasoning = { id: "r", encrypted_content: "secret", summary: [] }
	(initial, _) = AgentSession.init(5, Conversation.init([]), [])
	(proposed, _) = AgentSession.update(initial, ModelReplied(initial.request, Ok([Reasoning(reasoning)])))
	(accepted, finish) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	Ok(accepted.conversation) == Conversation.init([]).apply([Reasoning(Json.to_str(reasoning)), Answer("")]) and finish == [Commit(Finish(""))]
}

expect {
	var $events = []
	while $events.len() < 128 {
		$events = $events.append(Message("continue")).append(Answer("ok"))
	}
	match Conversation.init([]).apply($events) {
		Err(_) => False
		Ok(history) => {
			(_, finish) = AgentSession.init(5, history, [])
			(attaching, _) = AgentSession.init(5, history, [{ id: 7, role: "user", content: "again" }])
			(_, limit) = AgentSession.update(attaching, Committed(Messages(["again"])))
			finish == [Commit(Finish("ok"))] and limit == [Commit(Fail("Agent turn round limit reached"))]
		}
	}
}

expect {
	(initial, _) = AgentSession.init(5, Conversation.init([]), [])
	(stopped, commands) = AgentSession.update(initial, Committed(FinishSaved))
	commands == [Stopped("Unexpected commit acknowledgement")] and stopped.conversation == initial.conversation
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	(initial, _) = AgentSession.init(5, Conversation.init([]), [])
	(proposed, _) = AgentSession.update(initial, ModelReplied(initial.request, Ok([ToolCall(call)])))
	(missing, left) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	(extra, right) = AgentSession.update(proposed, Committed(BlockAccepted([WorkerCall(1), WorkerCall(2)])))
	match (left, right) {
		([Stopped(_)], [Stopped(_)]) => missing.conversation == initial.conversation and extra.conversation == initial.conversation
		_ => False
	}
}
