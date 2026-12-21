Conversation := {
	history : List(Item),
	inbox : List(Message),
	calls : List(PendingCall),
	round : U64,
}.{
	Role : [User, Worker, Direct, Developer]
	Message : { role : Role, content : Str }
	Tool : [Repl({ source : Str })]
	ToolCall : { call_id : Str, tool : Tool }
	PendingCall : { event_id : I64, call : ToolCall }
	Phase : [Commentary, FinalAnswer, Unspecified]
	# Reasoning is opaque replay data. Only the model provider interprets it.
	Reply : [Assistant(Str, Phase), ToolCall(ToolCall), Reasoning(Str)]
	Block : List(Reply)
	Completion : { replies : Block, input_tokens : [None, Some(I64)], reasoning_omitted : Bool }
	Event : [Message(Message), Assistant(Str, Phase), Reasoning(Str), Call(I64, ToolCall), ToolResult({ call_event_id : I64, output : Str }), Finished(Try({}, Str))]
	Item : [Message(Message), Assistant(Str, Phase), Reasoning(Str), Call(ToolCall), ToolResult({ call_id : Str, output : Str }), Failure(Str)]

	role_name : Role -> Str
	role_name = |role| match role {
		User => "user"
		Worker => "worker"
		Direct => "direct"
		Developer => "developer"
	}

	with_roles : List(Item) -> List(Item)
	with_roles = |history| history.map(
		|item| match item {
			Message({ role, content }) => Message({ role: User, content: Json.to_str({ message: { role: role_name(role), content } }) })
			_ => item
		},
	)

	parse_phase : [None, Some(Str)] -> Try(Phase, [InvalidPhase(Str)])
	parse_phase = |name| match name {
		None => Ok(Unspecified)
		Some("commentary") => Ok(Commentary)
		Some("final_answer") => Ok(FinalAnswer)
		Some(other) => Err(InvalidPhase(other))
	}

	phase_name : Phase -> [None, Some(Str)]
	phase_name = |phase| match phase {
		Unspecified => None
		Commentary => Some("commentary")
		FinalAnswer => Some("final_answer")
	}

	is_eq : Conversation, Conversation -> Bool
	is_eq = |a, b| a.history == b.history and a.inbox == b.inbox and a.calls == b.calls and a.round == b.round

	init : List(Message) -> Conversation
	init = |messages| Conversation.{ history: messages.map(|message| Message(message)), inbox: [], calls: [], round: 0 }

	summary_item : Str -> Item
	summary_item = |text| Assistant("Earlier session summary (for context only):\n${text}", Unspecified)

	restore : [None, Some(Str)], U64, List(Event) -> Try(Conversation, Str)
	restore = |summary, round, events| {
		history = match summary {
			None => []
			Some(text) => [summary_item(text)]
		}
		Conversation.{ history, inbox: [], calls: [], round }.apply(events)
	}

	receive : Conversation, Message -> Conversation
	receive = |self, message| { ..self, inbox: self.inbox.append(message) }

	# A receipt can precede the tool results that must appear before it in the model input.
	drain : Conversation -> Conversation
	drain = |self| if self.calls.is_empty() and !self.inbox.is_empty() {
		{ ..self, history: self.history.concat(self.inbox.map(|message| Message(message))), inbox: [] }
	} else {
		self
	}

	block : Block -> Try(Block, Str)
	block = |replies| {
		var $ids = []
		for reply in replies {
			match reply {
				ToolCall(call) => {
					if call.call_id.trim().is_empty() or $ids.any(|id| id == call.call_id) {
						return Err("Invalid tool call")
					}
					$ids = $ids.append(call.call_id)
				}
				Assistant(_, _) | Reasoning(_) => {}
			}
		}
		Ok(replies)
	}

	ends_turn : Block -> Bool
	ends_turn = |items| !items.any(
		|item| match item {
			ToolCall(_) => True
			_ => False
		},
	)

	committed_events : Block, List(I64) -> Try(List(Event), Str)
	committed_events = |proposal, ids| {
		var $remaining = ids
		var $events = []
		for item in proposal {
			event = match item {
				Assistant(text, phase) => Assistant(text, phase)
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
		if ids.is_empty() {
			Ok($events.append(Finished(Ok({}))))
		} else {
			Ok($events)
		}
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
					match outcome {
						Ok({}) => { ..prior, round: 0 }
						Err(detail) => { ..prior, history: prior.history.append(Failure(detail)), round: 0 }
					}
				}
				Reasoning(item) => { ..prior, history: prior.history.append(Reasoning(item)) }
				Assistant(text, phase) => { ..prior, history: prior.history.append(Assistant(text, phase)) }
				Call(event_id, call) => {
					..prior,
					calls: prior.calls.append({ event_id, call }),
					history: prior.history.append(Call(call)),
					round: if prior.calls.is_empty() {
						prior.round + 1
					} else {
						prior.round
					},
				}
				ToolResult({ call_event_id, output }) => match prior.calls {
					[{ event_id, call }, .. as rest] if event_id == call_event_id => {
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
	a = { call_id: "a", tool: Repl({ source: "1" }) }
	b = { ..a, call_id: "b" }
	c = { ..a, call_id: "c" }
	first = { role: User, content: "only the parser" }
	second = { role: User, content: "include tests" }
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
	log = [Call(10, { call_id: "a", tool: Repl({ source: "1" }) }), ToolResult({ call_event_id: 11, output: "wrong" })]
	Conversation.init([]).apply(log).is_err()
}
