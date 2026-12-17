import OpenAI
import Storage

Conversation := {
	agent : [Router, Worker],
	input : List(OpenAI.InputItem),
	inbox : List(OpenAI.InputItem),
	calls : List(Storage.PendingCall),
	round : U64,
}.{
	Block : List(OpenAI.Reply)

	is_eq : Conversation, Conversation -> Bool
	is_eq = |a, b| a.agent == b.agent and a.input == b.input and a.inbox == b.inbox and a.calls == b.calls and a.round == b.round

	init : [Router, Worker], List(Storage.Message) -> Conversation
	init = |agent, messages| Conversation.{ agent, input: messages.map(OpenAI.message_item), inbox: [], calls: [], round: 0 }

	receive : Conversation, Storage.Message -> Conversation
	receive = |self, message| {
		content = match self.agent {
			Router => Json.to_str({ message: message })
			Worker => message.content
		}
		item = OpenAI.message_item({ role: "user", content })
		{ ..self, inbox: self.inbox.append(item) }
	}

	# A receipt can precede the tool results that must appear before it in the model input.
	drain : Conversation -> Conversation
	drain = |self| if self.calls.is_empty() and !self.inbox.is_empty() {
		{ ..self, input: self.input.concat(self.inbox), inbox: [] }
	} else {
		self
	}

	block : Try(Block, Str) -> Try([Tools(Block), Answer(Storage.Answer)], Str)
	block = |response| {
		replies = response?
		var $ids = []
		var $text = []
		var $reasoning = []
		for reply in replies {
			match reply {
				ToolCall(call) => {
					if call.name != "repl" or call.call_id.trim().is_empty() or $ids.any(|id| id == call.call_id) {
						return Err("Invalid tool call")
					}
					$ids = $ids.append(call.call_id)
				}
				Text(part) => {
					$text = $text.append(part)
				}
				Reasoning(item) => {
					$reasoning = $reasoning.append(item)
				}
			}
		}
		if $ids.is_empty() {
			Ok(Answer({ reasoning: $reasoning, text: Str.join_with($text, "") }))
		} else {
			Ok(Tools(replies))
		}
	}

	committed_events : Block, List(I64) -> Try(List(Storage.TurnEvent), Str)
	committed_events = |proposal, ids| {
		var $remaining = ids
		var $events = []
		for item in proposal {
			event = match item {
				Text(text) => Assistant(text)
				Reasoning(reasoning) => Reasoning(reasoning)
				ToolCall(call) => match $remaining {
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
				Message(message) => prior.receive(message).drain()
				Reasoning(item) => { ..prior, input: prior.input.append(OpenAI.replay_item(Reasoning(item))) }
				Assistant(text) => { ..prior, input: prior.input.append(OpenAI.replay_item(Text(text))) }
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
				ToolResult({ call_event_id, output }) => match prior.calls {
					[call, .. as rest] if call.event_id == call_event_id => {
						updated = { ..prior, calls: rest, input: prior.input.append(OpenAI.tool_output(call.call_id, output)) }
						updated.drain()
					}
					_ => return Err("Tool result without its pending call")
				}
			}
		}
		Ok($conversation)
	}
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { ..a, call_id: "b" }
	c = { ..a, call_id: "c" }
	first = { role: "user", content: "only the parser" }
	second = { role: "user", content: "include tests" }
	log = [
		Call(10, a),
		Call(11, b),
		Message(first),
		ToolResult({ call_event_id: 10, output: "one" }),
		Message(second),
		ToolResult({ call_event_id: 11, output: "two" }),
		Call(16, c),
	]
	expected = [
		OpenAI.replay_item(ToolCall(a)),
		OpenAI.replay_item(ToolCall(b)),
		OpenAI.tool_output("a", "one"),
		OpenAI.tool_output("b", "two"),
		OpenAI.message_item(first),
		OpenAI.message_item(second),
		OpenAI.replay_item(ToolCall(c)),
	]
	Conversation.init(Worker, []).apply(log).map_ok(|history| history.input) == Ok(expected)
}

expect {
	log = [Call(10, { name: "repl", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: 11, output: "wrong" })]
	Conversation.init(Worker, []).apply(log).is_err()
}
