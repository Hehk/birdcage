import OpenAI
import Storage

Conversation := {
	input : List(OpenAI.InputItem),
	calls : List(Storage.PendingCall),
	round : U64,
	answer : [Pending, Answer(Str)],
}.{
	Block : { round : U64, replies : List(OpenAI.Reply), items : List(Storage.BlockItem) }

	is_eq : Conversation, Conversation -> Bool
	is_eq = |a, b| a.input == b.input and a.calls == b.calls and a.round == b.round and a.answer == b.answer

	init : List(Storage.Message) -> Conversation
	init = |messages| Conversation.{ input: messages.map(OpenAI.message_item), calls: [], round: 0, answer: Pending }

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

	apply : Conversation, List(Storage.TurnEvent) -> Try(Conversation, Str)
	apply = |initial, events| {
		var $conversation = initial
		for event in events {
			prior = $conversation
			$conversation = match event {
				Message(text) => { ..prior, input: prior.input.append(OpenAI.message_item({ role: "user", content: text })), answer: Pending }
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
}

expect {
	log = [Call(WorkerCall(10), { name: "repl", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: WorkerCall(11), output: "wrong" })]
	Conversation.init([]).apply(log).is_err()
}
