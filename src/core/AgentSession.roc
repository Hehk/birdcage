import Conversation
import OpenAI
import Storage

AgentSession := [].{
	Request : { turn : I64, sequence : U64 }
	State : { request : Request, conversation : Conversation, inbox : List(Storage.Incoming), phase : Phase }
	Phase : [AwaitingModel, RunningTool(Storage.PendingCall), Committing(Write)]
	Send : [Create({ to : Str, content : Str }), To({ to : Str, content : Str }), Summary(Str)]
	Action : [
		Received(Storage.Incoming),
		ModelReplied(Request, Try(List(OpenAI.Reply), Str)),
		ToolCompleted(Request, Try(Str, Str)),
		Committed(Ack),
	]
	Job : [Model(List(OpenAI.InputItem)), Tool(Storage.PendingCall)]
	Write : [Attach(List(Storage.Incoming)), Accept(Conversation.Block), Save(Storage.PendingCall, Str), Finish(Str), Fail(Str)]
	Ack : [Attached, BlockAccepted(List(I64)), ResultSaved, FinishSaved, FailureSaved]
	Cmd : [Keep, Launch(Job), Commit(Write), Stopped(Str), Closed]

	round_limit : U64
	round_limit = 64

	init : I64, Conversation, List(Storage.Incoming) -> (State, Cmd)
	init = |id, conversation, inbox| resume({ turn: id, sequence: 0 }, conversation, inbox)

	can_send : State, Request -> Bool
	can_send = |state, request| match state.phase {
		RunningTool(_) => request == state.request
		_ => False
	}

	update : State, Action -> (State, Cmd)
	update = |state, action| match (state.phase, action) {
		(_, Received(message)) => ({ ..state, inbox: state.inbox.append(message) }, Keep)
		(AwaitingModel, ModelReplied(request, response)) if request == state.request => {
			if !state.inbox.is_empty() {
				return attach(state)
			}
			match Conversation.block(response) {
				Ok(block) => commit(state, Accept(block))
				Err(detail) => commit(state, Fail(detail))
			}
		}
		(RunningTool(call), ToolCompleted(request, result)) if request == state.request => match result {
			Ok(output) => commit(state, Save(call, output))
			Err(detail) => (state, Stopped(detail))
		}
		(_, ModelReplied(_, _)) | (_, ToolCompleted(_, _)) => (state, Keep)
		(Committing(Attach(batch)), Committed(Attached)) => committed(state, batch.map(|{ role, content, .. }| Message({ role, content })))
		(Committing(Accept(block)), Committed(BlockAccepted(ids))) => match Conversation.committed_events(block, ids) {
			Ok(events) => committed(state, events)
			Err(detail) => (state, Stopped(detail))
		}
		(Committing(Save(call, output)), Committed(ResultSaved)) => committed(state, [ToolResult({ call_event_id: call.event_id, output })])
		(Committing(Finish(_)), Committed(FinishSaved)) | (Committing(Fail(_)), Committed(FailureSaved)) => (state, Closed)
		(_, Committed(_)) => (state, Stopped("Unexpected commit acknowledgement"))
	}
}

committed : AgentSession.State, List(Storage.TurnEvent) -> (AgentSession.State, AgentSession.Cmd)
committed = |state, events| match state.conversation.apply(events) {
	Ok(conversation) => resume(state.request, conversation, state.inbox)
	Err(detail) => (state, Stopped(detail))
}

# Recovery and successful writes pick the next job from the same committed history.
resume : AgentSession.Request, Conversation, List(Storage.Incoming) -> (AgentSession.State, AgentSession.Cmd)
resume = |request, conversation, inbox| {
	current = { request, conversation, inbox }
	next = { turn: request.turn, sequence: request.sequence + 1 }
	match (conversation.calls, inbox, conversation.answer) {
		([call, ..], _, _) => ({ request: next, conversation, inbox, phase: RunningTool(call) }, Launch(Tool(call)))
		([], [_, ..], _) => attach(current)
		([], [], Answer(text)) => commit(current, Finish(text))
		([], [], Pending) if conversation.round >= AgentSession.round_limit => commit(current, Fail("Agent turn round limit reached"))
		([], [], Pending) => ({ request: next, conversation, inbox, phase: AwaitingModel }, Launch(Model(conversation.input)))
	}
}

attach = |state| commit({ ..state, inbox: [] }, Attach(state.inbox))

commit = |{ request, conversation, inbox, .. }, write| ({ request, conversation, inbox, phase: Committing(write) }, Commit(write))

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	opening = { role: "user", content: "start" }
	(ready, _) = AgentSession.init(8, Conversation.init(Worker, [opening]), [])
	message = { id: 11, role: "user", content: "stop" }
	(interrupted, immediate) = AgentSession.update(ready, Received(message))
	(attaching, writes) = AgentSession.update(interrupted, ModelReplied(ready.request, Ok([ToolCall(call)])))
	(retry, work) = AgentSession.update(attaching, Committed(Attached))
	input = [OpenAI.message_item(opening), OpenAI.message_item({ role: "user", content: "stop" })]
	immediate == Keep and writes == Commit(Attach([message])) and attaching.conversation == ready.conversation and
		work == Launch(Model(input)) and retry.request != ready.request
}

expect {
	correction = { role: "user", content: "only the parser" }
	summary = { role: "worker", content: "finished" }
	batch = [{ id: 11, role: correction.role, content: correction.content }, { id: 12, role: summary.role, content: summary.content }]
	initial = Conversation.init(Router, [])
	(attaching, _) = AgentSession.init(8, initial, batch)
	(live, job) = AgentSession.update(attaching, Committed(Attached))
	replayed = initial.apply([Message(correction), Message(summary)])
	input = [correction, summary].map(|message| OpenAI.message_item({ role: "user", content: Json.to_str({ message: message }) }))
	Ok(live.conversation) == replayed and job == Launch(Model(input))
}

expect {
	first = { id: 11, role: "user", content: "first" }
	second = { id: 12, role: "user", content: "second" }
	(attaching, writes) = AgentSession.init(8, Conversation.init(Worker, []), [first])
	(waiting, immediate) = AgentSession.update(attaching, Received(second))
	(more, follow_up) = AgentSession.update(waiting, Committed(Attached))
	(_, work) = AgentSession.update(more, Committed(Attached))
	input = [OpenAI.message_item({ role: "user", content: "first" }), OpenAI.message_item({ role: "user", content: "second" })]
	writes == Commit(Attach([first])) and immediate == Keep and follow_up == Commit(Attach([second])) and work == Launch(Model(input))
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { name: "repl", call_id: "b", arguments: "{}" }
	first = { name: "repl", call_id: "a", arguments: "{}", event_id: 10 }
	second = { name: "repl", call_id: "b", arguments: "{}", event_id: 11 }
	replies : List(OpenAI.Reply)
	replies = [Text("Checking"), ToolCall(a), ToolCall(b)]
	(initial, _) = AgentSession.init(8, Conversation.init(Worker, []), [])
	(proposed, writes) = AgentSession.update(initial, ModelReplied(initial.request, Ok(replies)))
	(calling_a, run_a) = AgentSession.update(proposed, Committed(BlockAccepted([10, 11])))
	message = { id: 12, role: "user", content: "stop" }
	(interrupted, effects) = AgentSession.update(calling_a, Received(message))
	(saving, save_a) = AgentSession.update(interrupted, ToolCompleted(calling_a.request, Ok("one")))
	(calling_b, run_b) = AgentSession.update(saving, Committed(ResultSaved))

	log = [Assistant("Checking"), Call(10, a), Call(11, b), ToolResult({ call_event_id: 10, output: "one" })]
	match Conversation.init(Worker, []).apply(log) {
		Err(_) => False
		Ok(history) => {
			(resumed, restart) = AgentSession.init(8, history, [message])
			(saved, save_b) = AgentSession.update(resumed, ToolCompleted(resumed.request, Ok("two")))
			(completed, attachment) = AgentSession.update(saved, Committed(ResultSaved))
			input = replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "one")).append(OpenAI.tool_output("b", "two"))
			accepted = proposed.conversation == initial.conversation and writes == Commit(Accept([Assistant("Checking"), Call(a), Call(b)]))
			ordered = run_a == Launch(Tool(first)) and effects == Keep and save_a == Commit(Save(first, "one")) and saving.conversation == calling_a.conversation and run_b == Launch(Tool(second)) and calling_b.request != calling_a.request
			recovered = resumed.conversation == calling_b.conversation and restart == Launch(Tool(second)) and save_b == Commit(Save(second, "two"))
			accepted and ordered and recovered and completed.conversation.input == input and attachment == Commit(Attach([message]))
		}
	}
}

expect {
	call = ToolCall({ name: "repl", call_id: "a", arguments: "{}" })
	(ready, _) = AgentSession.init(8, Conversation.init(Router, []), [])
	(_, command) = AgentSession.update(ready, ModelReplied(ready.request, Ok([call, call])))
	command == Commit(Fail("Invalid tool call"))
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	(ready, _) = AgentSession.init(8, Conversation.init(Worker, []), [])
	reply = ModelReplied(ready.request, Ok([ToolCall(call)]))
	(proposed, _) = AgentSession.update(ready, reply)
	(duplicate, writes) = AgentSession.update(proposed, reply)
	(calling, _) = AgentSession.update(proposed, Committed(BlockAccepted([10])))
	(stale, early) = AgentSession.update(calling, ToolCompleted(ready.request, Ok("wrong")))
	result = ToolCompleted(calling.request, Ok("right"))
	(saving, _) = AgentSession.update(calling, result)
	(again, late) = AgentSession.update(saving, result)
	duplicate == proposed and writes == Keep and stale == calling and early == Keep and again == saving and late == Keep
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	match Conversation.init(Worker, []).apply([Call(10, call)]) {
		Err(_) => False
		Ok(history) => {
			(calling, _) = AgentSession.init(8, history, [])
			(interrupted, command) = AgentSession.update(calling, ToolCompleted(calling.request, Err("journal unavailable")))
			command == Stopped("journal unavailable") and interrupted.conversation == history
		}
	}
}

expect {
	(initial, _) = AgentSession.init(42, Conversation.init(Worker, []), [])
	failure = ModelReplied(initial.request, Err("offline"))
	(failing, write) = AgentSession.update(initial, failure)
	(_, done) = AgentSession.update(failing, Committed(FailureSaved))
	first = { id: 2, role: "user", content: "actually" }
	second = { id: 3, role: "user", content: "try again" }
	(one, _) = AgentSession.update(initial, Received(first))
	(two, _) = AgentSession.update(one, Received(second))
	(attaching, corrected) = AgentSession.update(two, failure)
	(_, work) = AgentSession.update(attaching, Committed(Attached))
	input = [OpenAI.message_item({ role: "user", content: "actually" }), OpenAI.message_item({ role: "user", content: "try again" })]
	write == Commit(Fail("offline")) and done == Closed and corrected == Commit(Attach([first, second])) and work == Launch(Model(input))
}

expect {
	replies : List(OpenAI.Reply)
	replies = [Text("all"), Text(" done")]
	(initial, _) = AgentSession.init(5, Conversation.init(Worker, []), [])
	(proposed, writes) = AgentSession.update(initial, ModelReplied(initial.request, Ok(replies)))
	(answered, finish) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	(_, closed) = AgentSession.update(answered, Committed(FinishSaved))
	writes == Commit(Accept([Answer("all"), Answer(" done")])) and
		Ok(answered.conversation) == Conversation.init(Worker, []).apply([Answer("all"), Answer(" done")]) and finish == Commit(Finish("all done")) and closed == Closed
}

expect {
	message = { id: 7, role: "user", content: "more" }
	match Conversation.init(Worker, []).apply([Answer("old")]) {
		Err(_) => False
		Ok(history) => {
			(attaching, writes) = AgentSession.init(5, history, [message])
			(_, work) = AgentSession.update(attaching, Committed(Attached))
			input = [OpenAI.replay_item(Text("old")), OpenAI.message_item({ role: "user", content: "more" })]
			writes == Commit(Attach([message])) and work == Launch(Model(input))
		}
	}
}

expect {
	reasoning : OpenAI.ReasoningItem
	reasoning = { id: "r", encrypted_content: "secret", summary: [] }
	(initial, _) = AgentSession.init(5, Conversation.init(Worker, []), [])
	(proposed, _) = AgentSession.update(initial, ModelReplied(initial.request, Ok([Reasoning(reasoning)])))
	(accepted, finish) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	accepted.conversation.input == [OpenAI.replay_item(Reasoning(reasoning)), OpenAI.replay_item(Text(""))] and finish == Commit(Finish(""))
}

expect {
	var $events = []
	while $events.len() < 128 {
		$events = $events.append(Message({ role: "user", content: "continue" })).append(Answer("ok"))
	}
	match Conversation.init(Worker, []).apply($events) {
		Err(_) => False
		Ok(history) => {
			(_, finish) = AgentSession.init(5, history, [])
			(attaching, _) = AgentSession.init(5, history, [{ id: 7, role: "user", content: "again" }])
			(_, limit) = AgentSession.update(attaching, Committed(Attached))
			finish == Commit(Finish("ok")) and limit == Commit(Fail("Agent turn round limit reached"))
		}
	}
}

expect {
	(initial, _) = AgentSession.init(5, Conversation.init(Worker, []), [])
	(stopped, command) = AgentSession.update(initial, Committed(FinishSaved))
	command == Stopped("Unexpected commit acknowledgement") and stopped.conversation == initial.conversation
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	(initial, _) = AgentSession.init(5, Conversation.init(Worker, []), [])
	(proposed, _) = AgentSession.update(initial, ModelReplied(initial.request, Ok([ToolCall(call)])))
	(missing, left) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	(extra, right) = AgentSession.update(proposed, Committed(BlockAccepted([1, 2])))
	match (left, right) {
		(Stopped(_), Stopped(_)) => missing.conversation == initial.conversation and extra.conversation == initial.conversation
		_ => False
	}
}
