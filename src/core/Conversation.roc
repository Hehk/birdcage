Conversation := {
	history : List(Item),
	inbox : List(Message),
	calls : List(PendingCall),
	round : U64,
}.{
	Message : { role : Str, content : Str }
	ToolCall : { name : Str, call_id : Str, arguments : Str }
	PendingCall : { name : Str, call_id : Str, arguments : Str, event_id : I64 }
	# Reasoning is opaque replay data. Only the model provider interprets it.
	Reply : [Text(Str), ToolCall(ToolCall), Reasoning(Str)]
	Block : List(Reply)
	Answer : { reasoning : List(Str), text : Str }
	Event : [Message(Message), Assistant(Str), Reasoning(Str), Call(I64, ToolCall), ToolResult({ call_event_id : I64, output : Str }), Finished(Try(Str, Str))]
	Item : [Message(Message), Assistant(Str), Reasoning(Str), Call(ToolCall), ToolResult({ call_id : Str, output : Str }), Failure(Str)]

	is_eq : Conversation, Conversation -> Bool
	is_eq = |a, b| a.history == b.history and a.inbox == b.inbox and a.calls == b.calls and a.round == b.round

	init : List(Message) -> Conversation
	init = |messages| Conversation.{ history: messages.map(|message| Message(message)), inbox: [], calls: [], round: 0 }

	receive : Conversation, Message -> Conversation
	receive = |self, message| { ..self, inbox: self.inbox.append(message) }

	# A receipt can precede the tool results that must appear before it in the model input.
	drain : Conversation -> Conversation
	drain = |self| if self.calls.is_empty() and !self.inbox.is_empty() {
		{ ..self, history: self.history.concat(self.inbox.map(|message| Message(message))), inbox: [] }
	} else {
		self
	}

	block : Try(Block, Str) -> Try([Tools(Block), Answer(Answer)], Str)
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

	committed_events : Block, List(I64) -> Try(List(Event), Str)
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

	apply : Conversation, List(Event) -> Try(Conversation, Str)
	apply = |initial, events| {
		var $conversation = initial
		for event in events {
			prior = $conversation
			$conversation = match event {
				Message(message) => prior.receive(message).drain()
				Finished(outcome) => {
					if !prior.calls.is_empty() {
						return Err("Turn finished with pending tool calls")
					}
					item = match outcome {
						Ok(answer) => Assistant(answer)
						Err(detail) => Failure(detail)
					}
					{ ..prior, history: prior.history.append(item), round: 0 }
				}
				Reasoning(item) => { ..prior, history: prior.history.append(Reasoning(item)) }
				Assistant(text) => { ..prior, history: prior.history.append(Assistant(text)) }
				Call(event_id, call) => {
					..prior,
					calls: prior.calls.append({ name: call.name, call_id: call.call_id, arguments: call.arguments, event_id }),
					history: prior.history.append(Call(call)),
					round: if prior.calls.is_empty() {
						prior.round + 1
					} else {
						prior.round
					},
				}
				ToolResult({ call_event_id, output }) => match prior.calls {
					[call, .. as rest] if call.event_id == call_event_id => {
						result = ToolResult({ call_id: call.call_id, output })
						updated = { ..prior, calls: rest, history: prior.history.append(result) }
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
	expected = [Call(a), Call(b), ToolResult({ call_id: "a", output: "one" }), ToolResult({ call_id: "b", output: "two" }), Message(first), Message(second), Call(c)]
	Conversation.init([]).apply(log).map_ok(|conversation| conversation.history) == Ok(expected)
}

expect {
	log = [Call(10, { name: "repl", call_id: "a", arguments: "{}" }), ToolResult({ call_event_id: 11, output: "wrong" })]
	Conversation.init([]).apply(log).is_err()
}
