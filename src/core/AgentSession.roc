import Conversation

AgentSession := [].{
	Request : { turn : I64, sequence : U64 }
	State : { request : Request, conversation : Conversation, phase : Phase }
	Checkpoint : { through_id : I64, summary : Str }
	Phase : [Compacting, AwaitingModel, RunningTool(Conversation.PendingCall), Committing(Write)]
	Send : [Create({ to : Str, content : Str }), To({ to : Str, content : Str }), Summary(Str)]
	Action : [
		Received(Conversation.Message),
		Compacted(Request, [None, Some(Checkpoint)]),
		ModelReplied(Request, Try(Conversation.Block, Str)),
		ToolCompleted(Request, Try(Str, Str)),
		Committed(Ack),
	]
	Job : [Compact, Model(Conversation), Tool(Conversation.PendingCall)]
	Write : [SaveContext(Checkpoint), Accept(Conversation.Block), Save(Conversation.PendingCall, Str), Fail(Str)]
	Ack : [ContextSaved(Conversation), BlockAccepted(List(I64)), ResultSaved, FailureSaved]
	Cmd : [Keep, Launch(Job), Commit(Write), Stopped(Str), Closed]

	# Soft limit on history bytes, not a provider token count.
	history_budget : U64
	history_budget = 256 * 1024

	round_limit : U64
	round_limit = 64

	init : I64, Conversation -> (State, Cmd)
	init = |id, conversation| resume({ turn: id, sequence: 0 }, conversation)

	can_send : State, Request -> Bool
	can_send = |state, request| match state.phase {
		RunningTool(_) => request == state.request
		_ => False
	}

	update : State, Action -> (State, Cmd)
	update = |state, action| match (state.phase, action) {
		(_, Received(message)) => ({ ..state, conversation: state.conversation.receive(message) }, Keep)
		(Compacting, Compacted(request, result)) if request == state.request => match result {
			Some(checkpoint) => commit(state, SaveContext(checkpoint))
			None => ask_model(request, state.conversation.drain())
		}
		(AwaitingModel, ModelReplied(request, response)) if request == state.request => {
			if !state.conversation.inbox.is_empty() {
				return resume(request, state.conversation.drain())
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
		(_, Compacted(_, _)) | (_, ModelReplied(_, _)) | (_, ToolCompleted(_, _)) => (state, Keep)
		(Committing(SaveContext(_)), Committed(ContextSaved(conversation))) => ask_model(state.request, conversation)
		(Committing(Accept(block)), Committed(BlockAccepted(ids))) => match Conversation.committed_events(block, ids) {
			Ok(_) if ids.is_empty() => (state, Closed)
			Ok(events) => committed(state, events)
			Err(detail) => (state, Stopped(detail))
		}
		(Committing(Save(call, output)), Committed(ResultSaved)) => committed(state, [ToolResult({ call_event_id: call.event_id, output })])
		(Committing(Fail(_)), Committed(FailureSaved)) => (state, Closed)
		(_, Committed(_)) => (state, Stopped("Unexpected commit acknowledgement"))
	}
}

committed : AgentSession.State, List(Conversation.Event) -> (AgentSession.State, AgentSession.Cmd)
committed = |state, events| match state.conversation.apply(events) {
	Ok(conversation) => resume(state.request, conversation)
	Err(detail) => (state, Stopped(detail))
}

# Recovery and successful writes pick the next job from the same committed history.
resume : AgentSession.Request, Conversation -> (AgentSession.State, AgentSession.Cmd)
resume = |request, conversation| {
	next = { turn: request.turn, sequence: request.sequence + 1 }
	match conversation.calls {
		[call, ..] => ({ request: next, conversation, phase: RunningTool(call) }, Launch(Tool(call)))
		[] if conversation.round >= AgentSession.round_limit => commit({ request, conversation }, Fail("Agent turn round limit reached"))
		[] if over_budget(conversation.history) => ({ request: next, conversation, phase: Compacting }, Launch(Compact))
		[] => ask_model(request, conversation)
	}
}

# Always make progress after a compaction attempt, even if the newest input alone exceeds the budget.
ask_model : AgentSession.Request, Conversation -> (AgentSession.State, AgentSession.Cmd)
ask_model = |request, conversation| {
	next = { ..request, sequence: request.sequence + 1 }
	({ request: next, conversation, phase: AwaitingModel }, Launch(Model(conversation)))
}

over_budget : List(Conversation.Item) -> Bool
over_budget = |history| {
	var $bytes = 0.U64
	for item in history {
		text = match item {
			Message(message) => message.content
			Assistant(content, _) | Reasoning(content) => content
			Call({ tool: Repl({ source }), .. }) => source
			ToolResult(result) => result.output
			Failure(_) => ""
		}
		$bytes = $bytes + text.to_utf8().len() + 64
		if $bytes >= AgentSession.history_budget {
			return True
		}
	}
	False
}

commit = |{ request, conversation, .. }, write| ({ request, conversation, phase: Committing(write) }, Commit(write))

expect {
	opening = { role: User, content: "read both files" }
	a = { call_id: "a", tool: Repl({ source: "1" }) }
	b = { ..a, call_id: "b" }
	initial = Conversation.init([opening]).apply([Call(11, a), Call(12, b)]) ?? {
		crash "invalid calls"
	}
	(first, _) = AgentSession.init(8, initial)
	large = Str.join_with(List.repeat("large output ", 22000), "")
	(saving, _) = AgentSession.update(first, ToolCompleted(first.request, Ok(large)))
	(second, next) = AgentSession.update(saving, Committed(ResultSaved))
	(saved, _) = AgentSession.update(second, ToolCompleted(second.request, Ok("done")))
	(compacting, job) = AgentSession.update(saved, Committed(ResultSaved))
	checkpoint = { through_id: 15, summary: "read both" }
	(_, stale) = AgentSession.update(compacting, Compacted(second.request, Some(checkpoint)))
	(committing, write) = AgentSession.update(compacting, Compacted(compacting.request, Some(checkpoint)))
	restored = Conversation.restore(Some(checkpoint.summary), 1, [Message(opening)]) ?? {
		crash "invalid checkpoint"
	}
	(ready, model) = AgentSession.update(committing, Committed(ContextSaved(restored)))
	waited = next == Launch(Tool({ event_id: 12, call: b })) and job == Launch(Compact)
	durable = stale == Keep and write == Commit(SaveContext(checkpoint)) and model == Launch(Model(restored))
	waited and durable and ready.conversation.round == 1 and ready.request.turn == first.request.turn
}

expect {
	opening = { role: User, content: "read file" }
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	large = Str.join_with(List.repeat("large output ", 22000), "")
	events = [Message(opening), Call(7, call), ToolResult({ call_event_id: 7, output: large })]
	prior = Conversation.init([]).apply(events) ?? {
		crash "invalid result"
	}
	(compacting, job) = AgentSession.init(5, prior)
	correction = { role: User, content: "stop" }
	(waiting, _) = AgentSession.update(compacting, Received(correction))
	(ready, fallback) = AgentSession.update(waiting, Compacted(compacting.request, None))
	(_, duplicate) = AgentSession.update(ready, Compacted(compacting.request, None))
	job == Launch(Compact) and fallback == Launch(Model(prior.receive(correction).drain())) and duplicate == Keep
}

expect {
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	opening = { role: User, content: "start" }
	(ready, _) = AgentSession.init(8, Conversation.init([opening]))
	message = { role: User, content: "stop" }
	(interrupted, immediate) = AgentSession.update(ready, Received(message))
	(retry, work) = AgentSession.update(interrupted, ModelReplied(ready.request, Ok([ToolCall(call)])))
	immediate == Keep and work == Launch(Model(Conversation.init([opening, message]))) and retry.request != ready.request
}

expect {
	correction = { role: User, content: "only the parser" }
	summary = { role: Worker, content: "finished" }
	initial = Conversation.init([])
	(ready, _) = AgentSession.init(8, initial)
	(one, _) = AgentSession.update(ready, Received(correction))
	(two, _) = AgentSession.update(one, Received(summary))
	(live, job) = AgentSession.update(two, ModelReplied(ready.request, Ok([Assistant("stale", Unspecified)])))
	replayed = initial.apply([Message(correction), Message(summary)])
	Ok(live.conversation) == replayed and job == Launch(Model(Conversation.init([correction, summary])))
}

expect {
	a = { call_id: "a", tool: Repl({ source: "1" }) }
	b = { call_id: "b", tool: Repl({ source: "2" }) }
	first = { call: a, event_id: 10 }
	second = { call: b, event_id: 11 }
	replies : Conversation.Block
	replies = [Assistant("Checking", Commentary), ToolCall(a), ToolCall(b)]
	(initial, _) = AgentSession.init(8, Conversation.init([]))
	(proposed, writes) = AgentSession.update(initial, ModelReplied(initial.request, Ok(replies)))
	(calling_a, run_a) = AgentSession.update(proposed, Committed(BlockAccepted([10, 11])))
	message = { role: User, content: "stop" }
	(interrupted, effects) = AgentSession.update(calling_a, Received(message))
	(saving, save_a) = AgentSession.update(interrupted, ToolCompleted(calling_a.request, Ok("one")))
	(calling_b, run_b) = AgentSession.update(saving, Committed(ResultSaved))

	log = [Assistant("Checking", Commentary), Call(10, a), Call(11, b), Message(message), ToolResult({ call_event_id: 10, output: "one" })]
	match Conversation.init([]).apply(log) {
		Err(_) => False
		Ok(history) => {
			(resumed, restart) = AgentSession.init(8, history)
			(saved, save_b) = AgentSession.update(resumed, ToolCompleted(resumed.request, Ok("two")))
			(completed, work) = AgentSession.update(saved, Committed(ResultSaved))
			history_items = [Assistant("Checking", Commentary), Call(a), Call(b), ToolResult({ call_id: "a", output: "one" }), ToolResult({ call_id: "b", output: "two" }), Message(message)]
			accepted = proposed.conversation == initial.conversation and writes == Commit(Accept(replies))
			ordered = run_a == Launch(Tool(first)) and effects == Keep and save_a == Commit(Save(first, "one")) and saving.conversation == interrupted.conversation and run_b == Launch(Tool(second)) and calling_b.request != calling_a.request
			recovered = resumed.conversation == calling_b.conversation and restart == Launch(Tool(second)) and save_b == Commit(Save(second, "two"))
			accepted and ordered and recovered and completed.conversation.history == history_items and work == Launch(Model(completed.conversation))
		}
	}
}

expect {
	call = ToolCall({ call_id: "a", tool: Repl({ source: "1" }) })
	(ready, _) = AgentSession.init(8, Conversation.init([]))
	blank = ToolCall({ call_id: " ", tool: Repl({ source: "1" }) })
	invalid = |items| {
		(_, command) = AgentSession.update(ready, ModelReplied(ready.request, Ok(items)))
		command == Commit(Fail("Invalid tool call"))
	}
	invalid([call, call]) and invalid([blank])
}

expect {
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	(ready, _) = AgentSession.init(8, Conversation.init([]))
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
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	match Conversation.init([]).apply([Call(10, call)]) {
		Err(_) => False
		Ok(history) => {
			(calling, _) = AgentSession.init(8, history)
			(interrupted, command) = AgentSession.update(calling, ToolCompleted(calling.request, Err("journal unavailable")))
			command == Stopped("journal unavailable") and interrupted.conversation == history
		}
	}
}

expect {
	(initial, _) = AgentSession.init(42, Conversation.init([]))
	failure = ModelReplied(initial.request, Err("offline"))
	(failing, write) = AgentSession.update(initial, failure)
	(_, done) = AgentSession.update(failing, Committed(FailureSaved))
	first = { role: User, content: "actually" }
	second = { role: User, content: "try again" }
	(one, _) = AgentSession.update(initial, Received(first))
	(two, _) = AgentSession.update(one, Received(second))
	(_, work) = AgentSession.update(two, failure)
	write == Commit(Fail("offline")) and done == Closed and work == Launch(Model(Conversation.init([first, second])))
}

expect {
	replies : Conversation.Block
	replies = [Assistant("Checking.", Commentary), Reasoning("opaque"), Assistant("Done.", FinalAnswer)]
	(initial, _) = AgentSession.init(5, Conversation.init([]))
	(finishing, write) = AgentSession.update(initial, ModelReplied(initial.request, Ok(replies)))
	(_, closed) = AgentSession.update(finishing, Committed(BlockAccepted([])))
	write == Commit(Accept(replies)) and closed == Closed
}

expect {
	reasoning = "opaque"
	(initial, _) = AgentSession.init(5, Conversation.init([]))
	(_, finish) = AgentSession.update(initial, ModelReplied(initial.request, Ok([Reasoning(reasoning)])))
	finish == Commit(Accept([Reasoning(reasoning)]))
}

expect {
	first = { role: User, content: "read the file" }
	call = { call_id: "read", tool: Repl({ source: "1" }) }
	retry = { role: User, content: "try the edit" }
	next = { role: User, content: "what did you read?" }
	log = [
		Message(first),
		Reasoning("opaque"),
		Assistant("reading", Unspecified),
		Call(5, call),
		ToolResult({ call_event_id: 5, output: "contents" }),
		Assistant("done", FinalAnswer),
		Finished(Ok({})),
		Message(retry),
		Finished(Err("offline")),
		Message(next),
	]
	match Conversation.init([]).apply(log) {
		Err(_) => False
		Ok(conversation) => {
			(_, job) = AgentSession.init(12, conversation)
			match job {
				Launch(Model(input)) => input.history == [
					Message(first),
					Reasoning("opaque"),
					Assistant("reading", Unspecified),
					Call(call),
					ToolResult({ call_id: "read", output: "contents" }),
					Assistant("done", FinalAnswer),
					Message(retry),
					Failure("offline"),
					Message(next),
				]
				_ => False
			}
		}
	}
}

expect {
	var $events = []
	while $events.len() < AgentSession.round_limit * 2 {
		id = $events.len().to_i64_try() ?? {
			crash "invalid event ID"
		}
		call = { call_id: id.to_str(), tool: Repl({ source: "1" }) }
		$events = $events.append(Call(id, call)).append(ToolResult({ call_event_id: id, output: "ok" }))
	}
	match Conversation.init([]).apply($events) {
		Err(_) => False
		Ok(history) => {
			(_, limit) = AgentSession.init(5, history)
			match history.apply([Finished(Err("Agent turn round limit reached")), Message({ role: User, content: "continue" })]) {
				Err(_) => False
				Ok(next) => {
					(_, job) = AgentSession.init(6, next)
					limit == Commit(Fail("Agent turn round limit reached")) and job == Launch(Model(next))
				}
			}
		}
	}
}

expect {
	(initial, _) = AgentSession.init(5, Conversation.init([]))
	(stopped, command) = AgentSession.update(initial, Committed(BlockAccepted([])))
	command == Stopped("Unexpected commit acknowledgement") and stopped.conversation == initial.conversation
}

expect {
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	(initial, _) = AgentSession.init(5, Conversation.init([]))
	(proposed, _) = AgentSession.update(initial, ModelReplied(initial.request, Ok([ToolCall(call)])))
	(missing, left) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	(extra, right) = AgentSession.update(proposed, Committed(BlockAccepted([1, 2])))
	match (left, right) {
		(Stopped(_), Stopped(_)) => missing.conversation == initial.conversation and extra.conversation == initial.conversation
		_ => False
	}
}
