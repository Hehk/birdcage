import OpenAI
import Storage

AgentTurn := [].{
	Call : Storage.PendingCall
	State : { conversation : Conversation, phase : Phase }
	Conversation : {
		input : List(OpenAI.InputItem),
		calls : List(Call),
		round : U64,
		answer : [Pending, Answer(Str)],
	}
	Block : { round : U64, replies : List(OpenAI.Reply), items : List(Storage.BlockItem) }
	Phase : [
		CheckingMessages,
		CheckingAfterFailure(Str),
		AwaitingModel,
		CommittingBlock(Block),
		RunningTool(Call),
		CommittingResult(Call, Str),
		Finishing(Str),
		CommittingFailure(Str),
		Done,
		LeaveOpen(Str),
	]
	Action : [
		Messages(List(Str)),
		ModelReplied(Try(List(OpenAI.Reply), Str)),
		BlockChecked(Storage.BlockResult),
		ToolCompleted(Try(Str, Str)),
		ResultSaved,
		FinishAttempted(Bool),
		FailureSaved,
	]

	round_limit : U64
	round_limit = 64

	init : List(Storage.Message), List(Storage.TurnEvent) -> State
	init = |messages, events| advance({ input: messages.map(OpenAI.message_item), calls: [], round: 0, answer: Pending }, events)

	update : State, Action -> State
	update = |state, action| match (state.phase, action) {
		(CheckingAfterFailure(detail), Messages([])) => { ..state, phase: CommittingFailure(detail) }
		(CheckingMessages, Messages(texts)) | (CheckingAfterFailure(_), Messages(texts)) => {
			conversation = with_messages(state.conversation, texts)
			phase = match conversation.answer {
				Answer(text) => Finishing(text)
				Pending if conversation.round >= round_limit => CommittingFailure("Agent turn round limit reached")
				Pending => AwaitingModel
			}
			{ conversation, phase }
		}
		(AwaitingModel, ModelReplied(response)) => match block(state.conversation.round + 1, response) {
			Ok(proposal) => { ..state, phase: CommittingBlock(proposal) }
			Err(detail) => { ..state, phase: CheckingAfterFailure(detail) }
		}
		(CommittingBlock(_), BlockChecked(Superseded)) | (Finishing(_), FinishAttempted(False)) => { ..state, phase: CheckingMessages }
		(CommittingBlock(proposal), BlockChecked(Accepted(ids))) => match committed_events(proposal, ids) {
			Ok(events) => advance(state.conversation, events)
			Err(detail) => { ..state, phase: LeaveOpen(detail) }
		}
		(RunningTool(_), ToolCompleted(Err(detail))) => { ..state, phase: LeaveOpen(detail) }
		(RunningTool(call), ToolCompleted(Ok(output))) => { ..state, phase: CommittingResult(call, output) }
		(CommittingResult(call, output), ResultSaved) => advance(state.conversation, [ToolResult({ call_event_id: call.event_id, output })])
		(Finishing(_), FinishAttempted(True)) | (CommittingFailure(_), FailureSaved) => { ..state, phase: Done }
		(Done, _) | (LeaveOpen(_), _) => state
		_ => { ..state, phase: LeaveOpen("Unexpected action for current turn phase") }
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

	committed_events : Block, List(Storage.CallId) -> Try(List(Storage.TurnEvent), Str)
	committed_events = |proposal, ids| {
		var $remaining = ids
		var $events = []
		for item in proposal.items {
			event = match item {
				Assistant(text) => Assistant(text)
				Answer(text) => Answer(text)
				Reasoning(json) => Reasoning(json)
				Call(call) => match $remaining {
					[] => return Err("Missing committed tool call ID")
					[id, .. as rest] => {
						$remaining = rest
						Call(id, call)
					}
				}
			}
			$events = $events.append(event)
		}
		if !$remaining.is_empty() {
			return Err("Unexpected committed tool call ID")
		}
		Ok($events)
	}

	advance : Conversation, List(Storage.TurnEvent) -> State
	advance = |conversation, events| match apply(conversation, events) {
		Err(detail) => { conversation, phase: LeaveOpen(detail) }
		Ok(next) => match next.calls {
			[call, ..] => { conversation: next, phase: RunningTool(call) }
			[] => { conversation: next, phase: CheckingMessages }
		}
	}
}

apply : AgentTurn.Conversation, List(Storage.TurnEvent) -> Try(AgentTurn.Conversation, Str)
apply = |initial, events| {
	var $conversation = initial
	for event in events {
		prior = $conversation
		$conversation = match event {
			Message(text) => with_messages(prior, [text])
			Reasoning(json) => {
				item = Json.parse(json).map_err(|_| "Invalid reasoning event")?
				{ ..prior, input: prior.input.append(OpenAI.replay_item(Reasoning(item))) }
			}
			Assistant(text) => { ..prior, input: prior.input.append(OpenAI.replay_item(Text(text))), answer: Pending }
			Answer(text) => {
				input = prior.input.append(OpenAI.replay_item(Text(text)))
				match prior.answer {
					Answer(prefix) => { ..prior, input, answer: Answer(prefix.concat(text)) }
					Pending => { ..prior, input, answer: Answer(text), round: prior.round + 1 }
				}
			}
			Call(event_id, call) => {
				..prior,
				calls: prior.calls.append({ name: call.name, call_id: call.call_id, arguments: call.arguments, event_id }),
				input: prior.input.append(OpenAI.replay_item(ToolCall(call))),
				round: if prior.calls.is_empty() {
					prior.round + 1
				} else {
					prior.round
				},
			}
			Finished(_) => return Err("Cannot resume a finished turn")
			ToolResult({ call_event_id, output }) => match prior.calls {
				[call, .. as rest] if call.event_id == call_event_id => { ..prior, calls: rest, input: prior.input.append(OpenAI.tool_output(call.call_id, output)) }
				_ => return Err("Tool result without its pending call")
			}
		}
	}
	Ok($conversation)
}

with_messages : AgentTurn.Conversation, List(Str) -> AgentTurn.Conversation
with_messages = |conversation, texts| {
	if texts.is_empty() {
		return conversation
	}
	messages = texts.map(|content| OpenAI.message_item({ role: "user", content }))
	{ ..conversation, input: conversation.input.concat(messages), answer: Pending }
}

user = |content| OpenAI.message_item({ role: "user", content })

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	initial = AgentTurn.init([], [Message("start")])
	ready = AgentTurn.update(initial, Messages([]))
	proposed = AgentTurn.update(ready, ModelReplied(Ok([ToolCall(call)])))
	superseded = AgentTurn.update(proposed, BlockChecked(Superseded))
	retry = AgentTurn.update(superseded, Messages(["stop"]))

	initial.phase == CheckingMessages and ready.phase == AwaitingModel and
		proposed.conversation == ready.conversation and superseded == initial and
			retry.phase == AwaitingModel and retry.conversation.input == [user("start"), user("stop")]
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { name: "repl", call_id: "b", arguments: "{}" }
	first = { name: "repl", call_id: "a", arguments: "{}", event_id: WorkerCall(10) }
	second = { name: "repl", call_id: "b", arguments: "{}", event_id: WorkerCall(11) }
	replies : List(OpenAI.Reply)
	replies = [Text("Checking"), ToolCall(a), ToolCall(b)]
	initial = AgentTurn.init([], [])
	ready = AgentTurn.update(initial, Messages([]))
	proposed = AgentTurn.update(ready, ModelReplied(Ok(replies)))
	calling_a = AgentTurn.update(proposed, BlockChecked(Accepted([WorkerCall(10), WorkerCall(11)])))
	saving_a = AgentTurn.update(calling_a, ToolCompleted(Ok("one")))
	calling_b = AgentTurn.update(saving_a, ResultSaved)

	resumed = AgentTurn.init([], [Assistant("Checking"), Call(WorkerCall(10), a), Call(WorkerCall(11), b), ToolResult({ call_event_id: WorkerCall(10), output: "one" })])
	saving_b = AgentTurn.update(resumed, ToolCompleted(Ok("two")))
	completed = AgentTurn.update(saving_b, ResultSaved)
	next = AgentTurn.update(completed, Messages([]))

	input = replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "one")).append(OpenAI.tool_output("b", "two"))
	accepted = proposed.phase == CommittingBlock({ round: 1, replies, items: [Assistant("Checking"), Call(a), Call(b)] }) and calling_a.phase == RunningTool(first)
	ordered = saving_a.phase == CommittingResult(first, "one") and saving_a.conversation == calling_a.conversation and calling_b.phase == RunningTool(second)
	recovered = resumed == calling_b and saving_b.phase == CommittingResult(second, "two")
	accepted and ordered and recovered and completed.phase == CheckingMessages and next.phase == AwaitingModel and next.conversation.input == input
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	calling = AgentTurn.init([], [Call(WorkerCall(10), call)])
	interrupted = AgentTurn.update(calling, ToolCompleted(Err("journal unavailable")))
	interrupted.phase == LeaveOpen("journal unavailable") and interrupted.conversation == calling.conversation
}

expect {
	log = [Call(WorkerCall(10), { name: "repl", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: WorkerCall(11), output: "wrong" })]
	match AgentTurn.init([], log).phase {
		LeaveOpen(_) => True
		_ => False
	}
}

expect {
	initial = AgentTurn.init([], [])
	ready = AgentTurn.update(initial, Messages([]))
	failed = AgentTurn.update(ready, ModelReplied(Err("offline")))

	failure = AgentTurn.update(failed, Messages([]))
	done = AgentTurn.update(failure, FailureSaved)
	retry = AgentTurn.update(failed, Messages(["retry"]))

	failed.phase == CheckingAfterFailure("offline") and failure.phase == CommittingFailure("offline") and done.phase == Done and
		retry.phase == AwaitingModel and retry.conversation.input == [user("retry")]
}

expect {
	replies : List(OpenAI.Reply)
	replies = [Text("all"), Text(" done")]
	initial = AgentTurn.init([], [])
	ready = AgentTurn.update(initial, Messages([]))
	proposed = AgentTurn.update(ready, ModelReplied(Ok(replies)))
	answered = AgentTurn.update(proposed, BlockChecked(Accepted([])))
	finishing = AgentTurn.update(answered, Messages([]))
	done = AgentTurn.update(finishing, FinishAttempted(True))

	proposed.phase == CommittingBlock({ round: 1, replies, items: [Answer("all"), Answer(" done")] }) and
		answered == AgentTurn.init([], [Answer("all"), Answer(" done")]) and finishing.phase == Finishing("all done") and done.phase == Done
}

expect {
	answered = AgentTurn.init([], [Answer("old")])
	finishing = AgentTurn.update(answered, Messages([]))
	interrupted = AgentTurn.update(finishing, FinishAttempted(False))
	retry = AgentTurn.update(interrupted, Messages(["more"]))

	interrupted == answered and retry.phase == AwaitingModel and retry.conversation.input == [OpenAI.replay_item(Text("old")), user("more")]
}

expect {
	reasoning : OpenAI.ReasoningItem
	reasoning = { id: "r", encrypted_content: "secret", summary: [] }
	encoded = Json.to_str(reasoning)
	initial = AgentTurn.init([], [])
	ready = AgentTurn.update(initial, Messages([]))
	proposal = AgentTurn.update(ready, ModelReplied(Ok([Reasoning(reasoning)])))
	accepted = AgentTurn.update(proposal, BlockChecked(Accepted([])))
	resumed = AgentTurn.init([], [Reasoning(encoded), Answer("")])
	finish = AgentTurn.update(resumed, Messages([]))

	accepted == resumed and finish.phase == Finishing("")
}

expect {
	var $events = []
	while $events.len() < 128 {
		$events = $events.append(Message("continue")).append(Answer("ok"))
	}
	last_round = AgentTurn.init([], $events)
	finish = AgentTurn.update(last_round, Messages([]))
	limit = AgentTurn.update(last_round, Messages(["again"]))
	finish.phase == Finishing("ok") and limit.phase == CommittingFailure("Agent turn round limit reached")
}

expect {
	initial = AgentTurn.init([], [Message("hello")])
	premature = AgentTurn.update(initial, FinishAttempted(True))
	match premature.phase {
		LeaveOpen(_) => premature.conversation == initial.conversation
		_ => False
	}
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	ready = AgentTurn.update(AgentTurn.init([], []), Messages([]))
	proposed = AgentTurn.update(ready, ModelReplied(Ok([ToolCall(call)])))
	missing = AgentTurn.update(proposed, BlockChecked(Accepted([])))
	extra = AgentTurn.update(proposed, BlockChecked(Accepted([WorkerCall(1), WorkerCall(2)])))
	match (missing.phase, extra.phase) {
		(LeaveOpen(_), LeaveOpen(_)) => missing.conversation == ready.conversation and extra.conversation == ready.conversation
		_ => False
	}
}
