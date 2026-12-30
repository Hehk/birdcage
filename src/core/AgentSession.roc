import Conversation

AgentSession := [].{
	Request : { turn : I64, sequence : U64 }
	Tokens : [None, Some(I64)]
	ModelFailure : [ContextLengthExceeded(Str, Bool), ModelError(Str)]
	Response : Try(Conversation.Completion, ModelFailure)
	State : { request : Request, conversation : Conversation, input_tokens : Tokens, phase : Phase }
	Checkpoint : { turn_id : I64, through_id : I64, summary : Str, rounds : U64 }
	Phase : [Compacting([Threshold, Overflow(Str)]), AwaitingModel([Initial, AfterCompaction]), RunningTool(Conversation.PendingCall), Committing(Write)]
	Send : [Create({ to : Str, content : Str }), To({ to : Str, content : Str }), Summary(Str)]
	Action : [
		Received(Conversation.Message),
		Compacted(Request, [None, Some(Checkpoint)]),
		ModelReplied(Request, Response),
		ToolCompleted(Request, Try(Str, Str)),
		Committed(Ack),
	]
	Job : [Compact([None, Some(Bool)]), Model(Conversation), Tool(Conversation.PendingCall)]
	Write : [SaveContext(Checkpoint), Accept(Conversation.Completion), Save(Conversation.PendingCall, Str), Fail(Str)]
	Ack : [ContextSaved(Conversation), BlockAccepted(List(I64)), ResultSaved, FailureSaved]
	Cmd : [Keep, Launch(Job), Commit(Write), Stopped(Str), Closed]

	input_token_threshold : I64
	input_token_threshold = 1_050_000 * 75 / 100

	round_limit : U64
	round_limit = 64

	init : I64, Conversation, Tokens -> (State, Cmd)
	init = |id, conversation, input_tokens| resume({ turn: id, sequence: 0 }, conversation, input_tokens)

	can_send : State, Request -> Bool
	can_send = |state, request| match state.phase {
		RunningTool(_) => request == state.request
		_ => False
	}

	update : State, Action -> (State, Cmd)
	update = |state, action| match (state.phase, action) {
		(_, Received(message)) => ({ ..state, conversation: state.conversation.receive(message) }, Keep)
		(Compacting(reason), Compacted(request, result)) if request == state.request => match (reason, result) {
			(_, Some(checkpoint)) => commit(state, SaveContext(checkpoint))
			(Threshold, None) => ask_model(request, state.conversation.drain(), Initial)
			(Overflow(detail), None) => commit(state, Fail(detail))
		}
		(AwaitingModel(attempt), ModelReplied(request, response)) if request == state.request => {
			if !state.conversation.inbox.is_empty() {
				return ask_model(request, state.conversation.drain(), attempt)
			}
			match response {
				Err(ContextLengthExceeded(detail, reasoning_omitted)) if attempt == Initial => compact(request, state.conversation, Overflow(detail), Some(reasoning_omitted))
				Err(ContextLengthExceeded(detail, _)) | Err(ModelError(detail)) => commit(state, Fail(detail))
				Ok(completion) => match Conversation.block(completion.replies) {
					Ok(block) => commit(state, Accept({ ..completion, replies: block }))
					Err(detail) => commit(state, Fail(detail))
				}
			}
		}
		(RunningTool(call), ToolCompleted(request, result)) if request == state.request => match result {
			Ok(output) => commit(state, Save(call, output))
			Err(detail) => (state, Stopped(detail))
		}
		(_, Compacted(_, _)) | (_, ModelReplied(_, _)) | (_, ToolCompleted(_, _)) => (state, Keep)
		(Committing(SaveContext(_)), Committed(ContextSaved(conversation))) => ask_model(state.request, conversation, AfterCompaction)
		(Committing(Accept({ replies, input_tokens, .. })), Committed(BlockAccepted(ids))) => match Conversation.committed_events(replies, ids) {
			Ok(_) if ids.is_empty() => (state, Closed)
			Ok(events) => committed({ ..state, input_tokens }, events)
			Err(detail) => (state, Stopped(detail))
		}
		(Committing(Save(call, output)), Committed(ResultSaved)) => committed(state, [ToolResult({ call_event_id: call.event_id, output })])
		(Committing(Fail(_)), Committed(FailureSaved)) => (state, Closed)
		(_, Committed(_)) => (state, Stopped("Unexpected commit acknowledgement"))
	}
}

committed : AgentSession.State, List(Conversation.Event) -> (AgentSession.State, AgentSession.Cmd)
committed = |state, events| match state.conversation.apply(events) {
	Ok(conversation) => resume(state.request, conversation, state.input_tokens)
	Err(detail) => (state, Stopped(detail))
}

# Recovery and successful writes pick the next job from the same committed history.
resume : AgentSession.Request, Conversation, AgentSession.Tokens -> (AgentSession.State, AgentSession.Cmd)
resume = |request, conversation, input_tokens| match conversation.calls {
	[call, ..] => ({ request: advance(request), conversation, input_tokens, phase: RunningTool(call) }, Launch(Tool(call)))
	[] if conversation.round >= AgentSession.round_limit => commit({ request, conversation, input_tokens }, Fail("Agent turn round limit reached"))
	[] => match input_tokens {
		Some(count) if count >= AgentSession.input_token_threshold => compact(request, conversation, Threshold, None)
		_ => ask_model(request, conversation, Initial)
	}
}

advance : AgentSession.Request -> AgentSession.Request
advance = |request| { ..request, sequence: request.sequence + 1 }

compact = |request, conversation, reason, rejected_omitted| ({ request: advance(request), conversation, input_tokens: None, phase: Compacting(reason) }, Launch(Compact(rejected_omitted)))

ask_model = |request, conversation, attempt| ({ request: advance(request), conversation, input_tokens: None, phase: AwaitingModel(attempt) }, Launch(Model(conversation)))

commit = |{ request, conversation, input_tokens, .. }, write| ({ request, conversation, input_tokens, phase: Committing(write) }, Commit(write))

expect AgentSession.input_token_threshold == 787_500

expect {
	history = Conversation.init([{ role: User, content: "next" }])
	(_, below) = AgentSession.init(8, history, Some(AgentSession.input_token_threshold - 1))
	(compacting, at_limit) = AgentSession.init(8, history, Some(AgentSession.input_token_threshold))
	correction = { role: User, content: "stop" }
	(waiting, _) = AgentSession.update(compacting, Received(correction))
	(ready, fallback) = AgentSession.update(waiting, Compacted(compacting.request, None))
	(recovering, recovery) = AgentSession.update(ready, ModelReplied(ready.request, Err(ContextLengthExceeded("too full", False))))
	(_, failed) = AgentSession.update(recovering, Compacted(recovering.request, None))
	below == Launch(Model(history)) and at_limit == Launch(Compact(None)) and fallback == Launch(Model(history.receive(correction).drain())) and
		recovery == Launch(Compact(Some(False))) and failed == Commit(Fail("too full"))
}

expect {
	a = { call_id: "a", tool: Repl({ source: "1" }) }
	b = { ..a, call_id: "b" }
	completion = { replies: [ToolCall(a), ToolCall(b)], input_tokens: Some(AgentSession.input_token_threshold), reasoning_omitted: True }
	(ready, _) = AgentSession.init(8, Conversation.init([]), None)
	(proposed, write) = AgentSession.update(ready, ModelReplied(ready.request, Ok(completion)))
	(first, _) = AgentSession.update(proposed, Committed(BlockAccepted([11, 12])))
	(saving, _) = AgentSession.update(first, ToolCompleted(first.request, Ok("one")))
	(second, next) = AgentSession.update(saving, Committed(ResultSaved))
	(saved, _) = AgentSession.update(second, ToolCompleted(second.request, Ok("two")))
	(compacting, job) = AgentSession.update(saved, Committed(ResultSaved))
	(_, stale) = AgentSession.update(compacting, Compacted(second.request, None))
	write == Commit(Accept(completion)) and next == Launch(Tool({ event_id: 12, call: b })) and job == Launch(Compact(None)) and stale == Keep
}

expect {
	original = Conversation.init([{ role: User, content: "five" }])
	(ready, _) = AgentSession.init(8, original, Some(AgentSession.input_token_threshold - 1))
	full = Err(ContextLengthExceeded("too full", False))
	(compacting, job) = AgentSession.update(ready, ModelReplied(ready.request, full))
	(_, omitted_job) = AgentSession.update(ready, ModelReplied(ready.request, Err(ContextLengthExceeded("too full", True))))
	(_, unavailable) = AgentSession.update(compacting, Compacted(compacting.request, None))
	checkpoint = { turn_id: 3, through_id: 4, summary: "first four", rounds: 0 }
	(saving, write) = AgentSession.update(compacting, Compacted(compacting.request, Some(checkpoint)))
	shorter = Conversation.restore(Some(checkpoint.summary), 1, [Message({ role: User, content: "five" })]) ?? {
		crash "invalid checkpoint"
	}
	(retry, send) = AgentSession.update(saving, Committed(ContextSaved(shorter)))
	(_, rejected) = AgentSession.update(retry, ModelReplied(retry.request, full))
	(_, unrelated) = AgentSession.update(ready, ModelReplied(ready.request, Err(ModelError("other"))))
	once = write == Commit(SaveContext(checkpoint)) and send == Launch(Model(shorter)) and retry.request != ready.request
	job == Launch(Compact(Some(False))) and omitted_job == Launch(Compact(Some(True))) and once and
		rejected == Commit(Fail("too full")) and unavailable == rejected and unrelated == Commit(Fail("other"))
}

expect {
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	opening = { role: User, content: "start" }
	(ready, _) = AgentSession.init(8, Conversation.init([opening]), None)
	message = { role: User, content: "stop" }
	(interrupted, immediate) = AgentSession.update(ready, Received(message))
	(retry, work) = AgentSession.update(interrupted, ModelReplied(ready.request, Ok({ replies: [ToolCall(call)], input_tokens: None, reasoning_omitted: False })))
	immediate == Keep and work == Launch(Model(Conversation.init([opening, message]))) and retry.request != ready.request
}

expect {
	correction = { role: User, content: "only the parser" }
	summary = { role: Worker, content: "finished" }
	initial = Conversation.init([])
	(ready, _) = AgentSession.init(8, initial, None)
	(one, _) = AgentSession.update(ready, Received(correction))
	(two, _) = AgentSession.update(one, Received(summary))
	(live, job) = AgentSession.update(two, ModelReplied(ready.request, Ok({ replies: [Assistant("stale", Unspecified)], input_tokens: None, reasoning_omitted: False })))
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
	(initial, _) = AgentSession.init(8, Conversation.init([]), None)
	completion = { replies, input_tokens: None, reasoning_omitted: False }
	(proposed, writes) = AgentSession.update(initial, ModelReplied(initial.request, Ok(completion)))
	(calling_a, run_a) = AgentSession.update(proposed, Committed(BlockAccepted([10, 11])))
	message = { role: User, content: "stop" }
	(interrupted, effects) = AgentSession.update(calling_a, Received(message))
	(saving, save_a) = AgentSession.update(interrupted, ToolCompleted(calling_a.request, Ok("one")))
	(calling_b, run_b) = AgentSession.update(saving, Committed(ResultSaved))

	log = [Assistant("Checking", Commentary), Call(10, a), Call(11, b), Message(message), ToolResult({ call_event_id: 10, output: "one" })]
	match Conversation.init([]).apply(log) {
		Err(_) => False
		Ok(history) => {
			(resumed, restart) = AgentSession.init(8, history, None)
			(saved, save_b) = AgentSession.update(resumed, ToolCompleted(resumed.request, Ok("two")))
			(completed, work) = AgentSession.update(saved, Committed(ResultSaved))
			history_items = [Assistant("Checking", Commentary), Call(a), Call(b), ToolResult({ call_id: "a", output: "one" }), ToolResult({ call_id: "b", output: "two" }), Message(message)]
			accepted = proposed.conversation == initial.conversation and writes == Commit(Accept(completion))
			ordered = run_a == Launch(Tool(first)) and effects == Keep and save_a == Commit(Save(first, "one")) and saving.conversation == interrupted.conversation and run_b == Launch(Tool(second)) and calling_b.request != calling_a.request
			recovered = resumed.conversation == calling_b.conversation and restart == Launch(Tool(second)) and save_b == Commit(Save(second, "two"))
			accepted and ordered and recovered and completed.conversation.history == history_items and work == Launch(Model(completed.conversation))
		}
	}
}

expect {
	call = ToolCall({ call_id: "a", tool: Repl({ source: "1" }) })
	(ready, _) = AgentSession.init(8, Conversation.init([]), None)
	blank = ToolCall({ call_id: " ", tool: Repl({ source: "1" }) })
	invalid = |items| {
		(_, command) = AgentSession.update(ready, ModelReplied(ready.request, Ok({ replies: items, input_tokens: None, reasoning_omitted: False })))
		command == Commit(Fail("Invalid tool call"))
	}
	invalid([call, call]) and invalid([blank])
}

expect {
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	(ready, _) = AgentSession.init(8, Conversation.init([]), None)
	reply = ModelReplied(ready.request, Ok({ replies: [ToolCall(call)], input_tokens: None, reasoning_omitted: False }))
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
			(calling, _) = AgentSession.init(8, history, None)
			(interrupted, command) = AgentSession.update(calling, ToolCompleted(calling.request, Err("journal unavailable")))
			command == Stopped("journal unavailable") and interrupted.conversation == history
		}
	}
}

expect {
	(initial, _) = AgentSession.init(42, Conversation.init([]), None)
	failure = ModelReplied(initial.request, Err(ModelError("offline")))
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
	(initial, _) = AgentSession.init(5, Conversation.init([]), None)
	completion = { replies, input_tokens: None, reasoning_omitted: False }
	(finishing, write) = AgentSession.update(initial, ModelReplied(initial.request, Ok(completion)))
	(_, closed) = AgentSession.update(finishing, Committed(BlockAccepted([])))
	write == Commit(Accept(completion)) and closed == Closed
}

expect {
	completion = { replies: [Reasoning("opaque")], input_tokens: None, reasoning_omitted: False }
	(initial, _) = AgentSession.init(5, Conversation.init([]), None)
	(_, finish) = AgentSession.update(initial, ModelReplied(initial.request, Ok(completion)))
	finish == Commit(Accept(completion))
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
			(_, job) = AgentSession.init(12, conversation, None)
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
			(_, limit) = AgentSession.init(5, history, None)
			match history.apply([Finished(Err("Agent turn round limit reached")), Message({ role: User, content: "continue" })]) {
				Err(_) => False
				Ok(next) => {
					(_, job) = AgentSession.init(6, next, None)
					limit == Commit(Fail("Agent turn round limit reached")) and job == Launch(Model(next))
				}
			}
		}
	}
}

expect {
	(initial, _) = AgentSession.init(5, Conversation.init([]), None)
	(stopped, command) = AgentSession.update(initial, Committed(BlockAccepted([])))
	command == Stopped("Unexpected commit acknowledgement") and stopped.conversation == initial.conversation
}

expect {
	call = { call_id: "a", tool: Repl({ source: "1" }) }
	(initial, _) = AgentSession.init(5, Conversation.init([]), None)
	(proposed, _) = AgentSession.update(initial, ModelReplied(initial.request, Ok({ replies: [ToolCall(call)], input_tokens: None, reasoning_omitted: False })))
	(missing, left) = AgentSession.update(proposed, Committed(BlockAccepted([])))
	(extra, right) = AgentSession.update(proposed, Committed(BlockAccepted([1, 2])))
	match (left, right) {
		(Stopped(_), Stopped(_)) => missing.conversation == initial.conversation and extra.conversation == initial.conversation
		_ => False
	}
}
