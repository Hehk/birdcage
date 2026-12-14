import OpenAI
import Storage

AgentTurn := [].{
	Call : Storage.PendingCall
	State : {
		input : List(OpenAI.InputItem),
		calls : List(Call),
		round : U64,
		outcome : [Pending, Answer(Str), Failed(Str)],
	}
	Block : { round : U64, replies : List(OpenAI.Reply), items : List(Storage.BlockItem) }
	Action : [
		Messages(List(Str)),
		ModelReplied(Try(List(OpenAI.Reply), Str)),
		BlockChecked(Storage.BlockResult),
		ToolCompleted(Try(Str, Str)),
		ResultSaved({ call_event_id : Str, output : Str }),
		FinishAttempted(Bool),
	]
	Cmd : [
		CheckMessages,
		RequestModel(List(OpenAI.InputItem)),
		AcceptBlock(Block),
		RunTool(Call),
		SaveResult(Call, Str),
		TryFinish(Str),
		Done,
		Fail(Str),
		LeaveOpen(Str),
	]

	round_limit : U64
	round_limit = 64

	init : List(Storage.Message), List(Storage.TurnEvent) -> (State, Cmd)
	init = |messages, events| advance({ input: messages.map(OpenAI.message_item), calls: [], round: 0, outcome: Pending }, events)

	update : State, Action -> (State, Cmd)
	update = |state, action| match action {
		Messages(texts) => {
			ready = with_messages(state, texts)
			cmd = match ready.outcome {
				Answer(text) => TryFinish(text)
				Failed(detail) => Fail(detail)
				Pending if ready.round >= round_limit => Fail("Agent turn round limit reached")
				Pending => RequestModel(ready.input)
			}
			(ready, cmd)
		}
		ModelReplied(response) => match block(state.round + 1, response) {
			Ok(proposal) => (state, AcceptBlock(proposal))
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

	block : U64, Try(List(OpenAI.Reply), Str) -> Try(Block, Str)
	block = |round, response| {
		replies = response?
		var $ids = []
		var $has_text = False
		for reply in replies {
			match reply {
				ToolCall(call) => {
					if call.name != "repl" or call.call_id.trim().is_empty() or $ids.any(|id| id == call.call_id) {
						return Err("Invalid tool call")
					}
					$ids = $ids.append(call.call_id)
				}
				Text(_) => {
					$has_text = True
				}
				Reasoning(_) => {}
			}
		}
		terminal = $ids.is_empty()
		items = replies.map(
			|reply| match reply {
				Text(content) => if terminal {
					Answer(content)
				} else {
					Assistant(content)
				}
				Reasoning(item) => Reasoning(Json.to_str(item))
				ToolCall(call) => Call(call)
			},
		)
		# A response with no text still needs a terminal event for recovery.
		Ok({
			round,
			replies,
			items: if terminal and !$has_text {
				items.append(Answer(""))
			} else {
				items
			},
		})
	}

	advance : State, List(Storage.TurnEvent) -> (State, Cmd)
	advance = |state, events| match apply(state, events) {
		Err(detail) => (state, LeaveOpen(detail))
		Ok(next) => match next.calls {
			[call, ..] => (next, RunTool(call))
			[] => (next, CheckMessages)
		}
	}
}

apply : AgentTurn.State, List(Storage.TurnEvent) -> Try(AgentTurn.State, Str)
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
			Finished(_) => return Err("Cannot resume a finished turn")
			ToolResult({ call_event_id, output }) => match state.calls {
				[call, .. as rest] if call.event_id == call_event_id => { ..state, calls: rest, input: state.input.append(OpenAI.tool_output(call.call_id, output)) }
				_ => return Err("Tool result without its pending call")
			}
		}
	}
	Ok($state)
}

with_messages : AgentTurn.State, List(Str) -> AgentTurn.State
with_messages = |state, texts| {
	if texts.is_empty() {
		return state
	}
	messages = texts.map(|content| OpenAI.message_item({ role: "user", content }))
	{ ..state, input: state.input.concat(messages), outcome: Pending }
}

user = |content| OpenAI.message_item({ role: "user", content })

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	(initial, check) = AgentTurn.init([], [Message("start")])
	(ready, request) = AgentTurn.update(initial, Messages([]))
	(proposed, accept) = AgentTurn.update(ready, ModelReplied(Ok([ToolCall(call)])))
	(superseded, refresh) = AgentTurn.update(proposed, BlockChecked(Superseded))
	(_, retry) = AgentTurn.update(superseded, Messages(["stop"]))

	check == CheckMessages and request == RequestModel([user("start")]) and
		accept == AcceptBlock({ round: 1, replies: [ToolCall(call)], items: [Call(call)] }) and refresh == CheckMessages and
			retry == RequestModel([user("start"), user("stop")])
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { name: "repl", call_id: "b", arguments: "{}" }
	first = { name: "repl", call_id: "a", arguments: "{}", event_id: "10" }
	second = { name: "repl", call_id: "b", arguments: "{}", event_id: "11" }
	replies : List(OpenAI.Reply)
	replies = [Text("Checking"), ToolCall(a), ToolCall(b)]
	accepted : List(Storage.TurnEvent)
	accepted = [Assistant("Checking"), Call("10", a), Call("11", b)]
	result_a = { call_event_id: "10", output: "one" }
	result_b = { call_event_id: "11", output: "two" }

	(initial, check) = AgentTurn.init([], [])
	(ready, request) = AgentTurn.update(initial, Messages([]))
	(proposed, accept) = AgentTurn.update(ready, ModelReplied(Ok(replies)))
	(calling_a, run_a) = AgentTurn.update(proposed, BlockChecked(Accepted(accepted)))
	(saving_a, save_a) = AgentTurn.update(calling_a, ToolCompleted(Ok("one")))
	(calling_b, run_b) = AgentTurn.update(saving_a, ResultSaved(result_a))

	(resumed, run_after_restart) = AgentTurn.init([], accepted.append(ToolResult(result_a)))
	(saving_b, save_b) = AgentTurn.update(resumed, ToolCompleted(Ok("two")))
	(completed, refresh) = AgentTurn.update(saving_b, ResultSaved(result_b))
	(_, next) = AgentTurn.update(completed, Messages([]))

	input = replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "one")).append(OpenAI.tool_output("b", "two"))
	started = check == CheckMessages and request == RequestModel([]) and accept == AcceptBlock({ round: 1, replies, items: [Assistant("Checking"), Call(a), Call(b)] })
	ordered = run_a == RunTool(first) and save_a == SaveResult(first, "one") and run_b == RunTool(second)
	recovered = resumed == calling_b and run_after_restart == run_b
	started and ordered and recovered and save_b == SaveResult(second, "two") and refresh == CheckMessages and next == RequestModel(input)
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	(calling, run) = AgentTurn.init([], [Call("10", call)])
	(_, interrupted) = AgentTurn.update(calling, ToolCompleted(Err("journal unavailable")))
	match run {
		RunTool(_) => interrupted == LeaveOpen("journal unavailable")
		_ => False
	}
}

expect {
	log = [Call("10", { name: "repl", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: "11", output: "wrong" })]
	(_, cmd) = AgentTurn.init([], log)
	match cmd {
		LeaveOpen(_) => True
		_ => False
	}
}

expect {
	(initial, check) = AgentTurn.init([], [])
	(ready, request) = AgentTurn.update(initial, Messages([]))
	(failed, refresh) = AgentTurn.update(ready, ModelReplied(Err("offline")))

	(_, failure) = AgentTurn.update(failed, Messages([]))
	(_, retry) = AgentTurn.update(failed, Messages(["retry"]))

	check == CheckMessages and request == RequestModel([]) and refresh == CheckMessages and
		failure == Fail("offline") and retry == RequestModel([user("retry")])
}

expect {
	replies : List(OpenAI.Reply)
	replies = [Text("all"), Text(" done")]
	(initial, check) = AgentTurn.init([], [])
	(ready, request) = AgentTurn.update(initial, Messages([]))
	(proposed, accept) = AgentTurn.update(ready, ModelReplied(Ok(replies)))
	(answered, refresh) = AgentTurn.update(proposed, BlockChecked(Accepted([Answer("all"), Answer(" done")])))
	(finishing, finish) = AgentTurn.update(answered, Messages([]))
	(_, done) = AgentTurn.update(finishing, FinishAttempted(True))

	check == CheckMessages and request == RequestModel([]) and
		accept == AcceptBlock({ round: 1, replies, items: [Answer("all"), Answer(" done")] }) and refresh == CheckMessages and
			finish == TryFinish("all done") and done == Done
}

expect {
	(answered, check) = AgentTurn.init([], [Answer("old")])
	(finishing, finish) = AgentTurn.update(answered, Messages([]))
	(interrupted, refresh) = AgentTurn.update(finishing, FinishAttempted(False))
	(_, retry) = AgentTurn.update(interrupted, Messages(["more"]))

	check == CheckMessages and finish == TryFinish("old") and refresh == CheckMessages and
		retry == RequestModel([OpenAI.replay_item(Text("old")), user("more")])
}

expect {
	reasoning : OpenAI.ReasoningItem
	reasoning = { id: "r", encrypted_content: "secret", summary: [] }
	encoded = Json.to_str(reasoning)
	(initial, check) = AgentTurn.init([], [])
	(ready, request) = AgentTurn.update(initial, Messages([]))
	(_, accept) = AgentTurn.update(ready, ModelReplied(Ok([Reasoning(reasoning)])))

	(resumed, refresh) = AgentTurn.init([], [Reasoning(encoded), Answer("")])
	(_, finish) = AgentTurn.update(resumed, Messages([]))

	check == CheckMessages and request == RequestModel([]) and
		accept == AcceptBlock({ round: 1, replies: [Reasoning(reasoning)], items: [Reasoning(encoded), Answer("")] }) and refresh == CheckMessages and finish == TryFinish("")
}

expect {
	var $events = []
	while $events.len() < 128 {
		$events = $events.append(Message("continue")).append(Answer("ok"))
	}
	(last_round, check) = AgentTurn.init([], $events)
	(_, finish) = AgentTurn.update(last_round, Messages([]))
	(_, limit) = AgentTurn.update(last_round, Messages(["again"]))

	check == CheckMessages and finish == TryFinish("ok") and limit == Fail("Agent turn round limit reached")
}
