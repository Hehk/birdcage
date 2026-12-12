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

commands : List(Storage.TurnEvent), List(WorkerTurn.Action) -> List(WorkerTurn.Cmd)
commands = |log, actions| {
	(initial, first) = WorkerTurn.init([], log)
	var $state = initial
	var $cmds = [first]
	for action in actions {
		(next, cmd) = WorkerTurn.update($state, action)
		$state = next
		$cmds = $cmds.append(cmd)
	}
	$cmds
}

user = |content| OpenAI.message_item({ role: "user", content })

expect {
	call = { name: "codemode", call_id: "a", arguments: "{}" }
	commands(
		[Message("start")],
		[Messages([]), ModelReplied(Ok([ToolCall(call)])), BlockChecked(Superseded), Messages(["stop"])],
	) == [
		CheckMessages,
		RequestModel([user("start")]),
		AcceptBlock([Call(call)]),
		CheckMessages,
		RequestModel([user("start"), user("stop")]),
	]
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
	result = { call_event_id: "10", output: "one" }
	rest = [ToolCompleted(Ok("two")), ResultSaved({ call_event_id: "11", output: "two" }), Messages([])]
	input = replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "one")).append(OpenAI.tool_output("b", "two"))
	suffix = [RunTool(second), SaveResult(second, "two"), CheckMessages, RequestModel(input)]
	live = commands([], [Messages([]), ModelReplied(Ok(replies)), BlockChecked(Accepted(accepted)), ToolCompleted(Ok("one")), ResultSaved(result)].concat(rest))
	resumed = commands(accepted.append(ToolResult(result)), rest)
	live == [CheckMessages, RequestModel([]), AcceptBlock([Assistant("Checking"), Call(a), Call(b)]), RunTool(first), SaveResult(first, "one")].concat(suffix) and resumed == suffix
}

expect {
	call = { name: "codemode", call_id: "a", arguments: "{}" }
	match commands([Call("10", call)], [ToolCompleted(Err("journal unavailable"))]) {
		[RunTool(_), LeaveOpen("journal unavailable")] => True
		_ => False
	}
}

expect {
	log = [Call("10", { name: "codemode", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: "11", output: "wrong" })]
	match commands(log, []) {
		[LeaveOpen(_)] => True
		_ => False
	}
}

expect {
	failed = [Messages([]), ModelReplied(Err("offline"))]
	commands([], failed.append(Messages([]))) == [CheckMessages, RequestModel([]), CheckMessages, Fail("offline")] and
		commands([], failed.append(Messages(["retry"]))) == [CheckMessages, RequestModel([]), CheckMessages, RequestModel([user("retry")])]
}

expect {
	commands(
		[],
		[Messages([]), ModelReplied(Ok([Text("all"), Text(" done")])), BlockChecked(Accepted([Answer("all"), Answer(" done")])), Messages([]), FinishAttempted(True)],
	) == [CheckMessages, RequestModel([]), AcceptBlock([Answer("all"), Answer(" done")]), CheckMessages, TryFinish("all done"), Done]
}

expect {
	commands([Answer("old")], [Messages([]), FinishAttempted(False), Messages(["more"])]) == [
		CheckMessages,
		TryFinish("old"),
		CheckMessages,
		RequestModel([OpenAI.replay_item(Text("old")), user("more")]),
	]
}

expect {
	reasoning : OpenAI.ReasoningItem
	reasoning = { id: "r", encrypted_content: "secret", summary: [] }
	encoded = Json.to_str(reasoning)
	commands([], [Messages([]), ModelReplied(Ok([Reasoning(reasoning)]))]) == [CheckMessages, RequestModel([]), AcceptBlock([Reasoning(encoded), Answer("")])] and
		commands([Reasoning(encoded), Answer("")], [Messages([])]) == [CheckMessages, TryFinish("")]
}

expect {
	var $events = []
	while $events.len() < 128 {
		$events = $events.append(Message("continue")).append(Answer("ok"))
	}
	commands($events, [Messages([])]) == [CheckMessages, TryFinish("ok")] and
		commands($events, [Messages(["again"])]) == [CheckMessages, Fail("Agent turn round limit reached")]
}
