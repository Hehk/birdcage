import AgentTurn
import OpenAI
import Storage

WorkerTurn := [].{
	State : {
		input : List(OpenAI.InputItem),
		calls : List(AgentTurn.Call),
		round : U64,
		outcome : [Pending, Answer(Str), Failed(Str)],
	}
	Action : [
		Messages(List(Str)),
		ModelReplied(AgentTurn.ModelResult),
		BlockChecked(Storage.BlockResult),
		ToolCompleted(Try(Str, Str)),
		ResultSaved({ call_event_id : Str, output : Str }),
		FinishAttempted(Bool),
	]
	Cmd : [
		CheckMessages,
		RequestModel(List(OpenAI.InputItem)),
		AcceptBlock(List(Storage.BlockItem)),
		RunTool(AgentTurn.Call),
		SaveResult(AgentTurn.Call, Str),
		TryFinish(Str),
		Done,
		Fail(Str),
		LeaveOpen(Str),
	]

	init : List(Storage.Message), List(Storage.TurnEvent) -> (State, Cmd)
	init = |messages, events| advance({ input: messages.map(OpenAI.message_item), calls: [], round: 0, outcome: Pending }, events)

	update : State, Action -> (State, Cmd)
	update = |state, action| match action {
		Messages(texts) => {
			ready = with_messages(state, texts)
			cmd = match ready.outcome {
				Answer(text) => TryFinish(text)
				Failed(detail) => Fail(detail)
				Pending if ready.round >= AgentTurn.round_limit => Fail("Agent turn round limit reached")
				Pending => RequestModel(ready.input)
			}
			(ready, cmd)
		}
		ModelReplied(response) => match block(response) {
			Ok(items) => (state, AcceptBlock(items))
			Err(detail) => ({ ..state, outcome: Failed(detail) }, CheckMessages)
		}
		BlockChecked(Superseded) | FinishAttempted(False) => (state, CheckMessages)
		BlockChecked(Accepted(events)) => advance(state, events)
		ToolCompleted(Err(detail)) => (state, LeaveOpen(detail))
		ToolCompleted(Ok(output)) => match state.calls {
			[call, ..] => (state, SaveResult(call, output))
			[] => (state, LeaveOpen("Tool result without its pending call"))
		}
		ResultSaved(result) => advance(state, [ToolResult(result)])
		FinishAttempted(True) => (state, Done)
	}
}

advance : WorkerTurn.State, List(Storage.TurnEvent) -> (WorkerTurn.State, WorkerTurn.Cmd)
advance = |state, events| match apply(state, events) {
	Err(detail) => (state, LeaveOpen(detail))
	Ok(next) => match next.calls {
		[call, ..] => (next, RunTool(call))
		[] => (next, CheckMessages)
	}
}

apply : WorkerTurn.State, List(Storage.TurnEvent) -> Try(WorkerTurn.State, Str)
apply = |initial, events| {
	var $state = initial
	for event in events {
		state = $state
		$state = match event {
			Message(text) => with_messages(state, [text])
			Reasoning(json) => {
				item = Json.parse(json).map_err(|_| "Invalid reasoning event")?
				{ ..state, input: state.input.append(OpenAI.replay_item(Reasoning(item))) }
			}
			Assistant(text) => { ..state, input: state.input.append(OpenAI.replay_item(Text(text))), outcome: Pending }
			Answer(text) => {
				input = state.input.append(OpenAI.replay_item(Text(text)))
				match state.outcome {
					Answer(prior) => { ..state, input, outcome: Answer(prior.concat(text)) }
					_ => { ..state, input, outcome: Answer(text), round: state.round + 1 }
				}
			}
			Call(event_id, call) => {
				..state,
				calls: state.calls.append({ name: call.name, call_id: call.call_id, arguments: call.arguments, event_id }),
				input: state.input.append(OpenAI.replay_item(ToolCall(call))),
				round: if state.calls.is_empty() {
					state.round + 1
				} else {
					state.round
				},
			}
			Finished(_) => return Err("Cannot resume a finished worker turn")
			ToolResult({ call_event_id, output }) => match state.calls {
				[call, .. as rest] if call.event_id == call_event_id => { ..state, calls: rest, input: state.input.append(OpenAI.tool_output(call.call_id, output)) }
				_ => return Err("Tool result without its pending call")
			}
		}
	}
	Ok($state)
}

with_messages : WorkerTurn.State, List(Str) -> WorkerTurn.State
with_messages = |state, texts| {
	if texts.is_empty() {
		return state
	}
	messages = texts.map(|content| OpenAI.message_item({ role: "user", content }))
	{ ..state, input: state.input.concat(messages), outcome: Pending }
}

block : AgentTurn.ModelResult -> Try(List(Storage.BlockItem), Str)
block = |response| {
	replies = response?
	kind = AgentTurn.classify(replies)?
	# Even a response with no text needs a terminal event for recovery.
	var $items = []
	var $has_text = False
	for reply in replies {
		item = match reply {
			Text(content) => {
				$has_text = True
				match kind {
					Answer(_) => Answer(content)
					Calls(_) => Assistant(content)
				}
			}
			Reasoning(reasoning) => Reasoning(Json.to_str(reasoning))
			ToolCall(call) => Call(call)
		}
		$items = $items.append(item)
	}
	match kind {
		Answer(_) if !$has_text => Ok($items.append(Answer("")))
		_ => Ok($items)
	}
}

user = |content| OpenAI.message_item({ role: "user", content })

expect {
	call = { name: "codemode", call_id: "a", arguments: "{}" }
	(initial, check) = WorkerTurn.init([], [Message("start")])
	(ready, request) = WorkerTurn.update(initial, Messages([]))
	(proposed, accept) = WorkerTurn.update(ready, ModelReplied(Ok([ToolCall(call)])))
	(superseded, refresh) = WorkerTurn.update(proposed, BlockChecked(Superseded))
	(_, retry) = WorkerTurn.update(superseded, Messages(["stop"]))

	check == CheckMessages and request == RequestModel([user("start")]) and
		accept == AcceptBlock([Call(call)]) and refresh == CheckMessages and
			retry == RequestModel([user("start"), user("stop")])
}

expect {
	a = { name: "codemode", call_id: "a", arguments: "{}" }
	b = { name: "codemode", call_id: "b", arguments: "{}" }
	first = { name: "codemode", call_id: "a", arguments: "{}", event_id: "10" }
	second = { name: "codemode", call_id: "b", arguments: "{}", event_id: "11" }
	replies : List(OpenAI.Reply)
	replies = [Text("Checking"), ToolCall(a), ToolCall(b)]
	accepted : List(Storage.TurnEvent)
	accepted = [Assistant("Checking"), Call("10", a), Call("11", b)]
	result_a = { call_event_id: "10", output: "one" }
	result_b = { call_event_id: "11", output: "two" }

	(initial, check) = WorkerTurn.init([], [])
	(ready, request) = WorkerTurn.update(initial, Messages([]))
	(proposed, accept) = WorkerTurn.update(ready, ModelReplied(Ok(replies)))
	(calling_a, run_a) = WorkerTurn.update(proposed, BlockChecked(Accepted(accepted)))
	(saving_a, save_a) = WorkerTurn.update(calling_a, ToolCompleted(Ok("one")))
	(calling_b, run_b) = WorkerTurn.update(saving_a, ResultSaved(result_a))

	(resumed, run_after_restart) = WorkerTurn.init([], accepted.append(ToolResult(result_a)))
	(saving_b, save_b) = WorkerTurn.update(resumed, ToolCompleted(Ok("two")))
	(completed, refresh) = WorkerTurn.update(saving_b, ResultSaved(result_b))
	(_, next) = WorkerTurn.update(completed, Messages([]))

	input = replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "one")).append(OpenAI.tool_output("b", "two"))
	started = check == CheckMessages and request == RequestModel([]) and accept == AcceptBlock([Assistant("Checking"), Call(a), Call(b)])
	ordered = run_a == RunTool(first) and save_a == SaveResult(first, "one") and run_b == RunTool(second)
	recovered = resumed == calling_b and run_after_restart == run_b
	started and ordered and recovered and save_b == SaveResult(second, "two") and refresh == CheckMessages and next == RequestModel(input)
}

expect {
	call = { name: "codemode", call_id: "a", arguments: "{}" }
	(calling, run) = WorkerTurn.init([], [Call("10", call)])
	(_, interrupted) = WorkerTurn.update(calling, ToolCompleted(Err("journal unavailable")))
	match run {
		RunTool(_) => interrupted == LeaveOpen("journal unavailable")
		_ => False
	}
}

expect {
	log = [Call("10", { name: "codemode", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: "11", output: "wrong" })]
	(_, cmd) = WorkerTurn.init([], log)
	match cmd {
		LeaveOpen(_) => True
		_ => False
	}
}

expect {
	(initial, check) = WorkerTurn.init([], [])
	(ready, request) = WorkerTurn.update(initial, Messages([]))
	(failed, refresh) = WorkerTurn.update(ready, ModelReplied(Err("offline")))

	(_, failure) = WorkerTurn.update(failed, Messages([]))
	(_, retry) = WorkerTurn.update(failed, Messages(["retry"]))

	check == CheckMessages and request == RequestModel([]) and refresh == CheckMessages and
		failure == Fail("offline") and retry == RequestModel([user("retry")])
}

expect {
	(initial, check) = WorkerTurn.init([], [])
	(ready, request) = WorkerTurn.update(initial, Messages([]))
	(proposed, accept) = WorkerTurn.update(ready, ModelReplied(Ok([Text("all"), Text(" done")])))
	(answered, refresh) = WorkerTurn.update(proposed, BlockChecked(Accepted([Answer("all"), Answer(" done")])))
	(finishing, finish) = WorkerTurn.update(answered, Messages([]))
	(_, done) = WorkerTurn.update(finishing, FinishAttempted(True))

	check == CheckMessages and request == RequestModel([]) and
		accept == AcceptBlock([Answer("all"), Answer(" done")]) and refresh == CheckMessages and
			finish == TryFinish("all done") and done == Done
}

expect {
	(answered, check) = WorkerTurn.init([], [Answer("old")])
	(finishing, finish) = WorkerTurn.update(answered, Messages([]))
	(interrupted, refresh) = WorkerTurn.update(finishing, FinishAttempted(False))
	(_, retry) = WorkerTurn.update(interrupted, Messages(["more"]))

	check == CheckMessages and finish == TryFinish("old") and refresh == CheckMessages and
		retry == RequestModel([OpenAI.replay_item(Text("old")), user("more")])
}

expect {
	reasoning : OpenAI.ReasoningItem
	reasoning = { id: "r", encrypted_content: "secret", summary: [] }
	encoded = Json.to_str(reasoning)
	(initial, check) = WorkerTurn.init([], [])
	(ready, request) = WorkerTurn.update(initial, Messages([]))
	(_, accept) = WorkerTurn.update(ready, ModelReplied(Ok([Reasoning(reasoning)])))

	(resumed, refresh) = WorkerTurn.init([], [Reasoning(encoded), Answer("")])
	(_, finish) = WorkerTurn.update(resumed, Messages([]))

	check == CheckMessages and request == RequestModel([]) and
		accept == AcceptBlock([Reasoning(encoded), Answer("")]) and refresh == CheckMessages and finish == TryFinish("")
}

expect {
	var $events = []
	while $events.len() < 128 {
		$events = $events.append(Message("continue")).append(Answer("ok"))
	}
	(last_round, check) = WorkerTurn.init([], $events)
	(_, finish) = WorkerTurn.update(last_round, Messages([]))
	(_, limit) = WorkerTurn.update(last_round, Messages(["again"]))

	check == CheckMessages and finish == TryFinish("ok") and limit == Fail("Agent turn round limit reached")
}
