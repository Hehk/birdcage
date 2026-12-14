import AgentTurn
import OpenAI
import Storage

RouterLog := [].{
	message_text : Storage.Message -> Str
	message_text = |message| Json.to_str({ message: message })

	resume : Str, List(Storage.Message), List(Storage.RouterEvent) -> Try((AgentTurn.State, AgentTurn.Cmd), Str)
	resume = |source, messages, log| {
		var $step = AgentTurn.init(messages, [])
		for entry in log {
			(state, _) = $step
			events = decode(source, state, entry)?
			$step = AgentTurn.advance(state, events)
			match $step {
				(_, LeaveOpen(detail)) => return Err(detail)
				_ => {}
			}
		}
		Ok($step)
	}

	# The REPL journal is addressed by source-round, with a suffix only for multi-call blocks.
	events_for : Str, AgentTurn.Block -> List(Storage.TurnEvent)
	events_for = |source, block| {
		var $count = 0.U64
		for item in block.items {
			match item {
				Call(_) => {
					$count = $count + 1
				}
				_ => {}
			}
		}
		base = "${source}-${block.round.to_str()}"
		var $index = 0.U64
		var $events = []
		for item in block.items {
			event = match item {
				Assistant(text) => Assistant(text)
				Answer(text) => Answer(text)
				Reasoning(json) => Reasoning(json)
				Call(call) => {
					$index = $index + 1
					id = if $count == 1 {
						base
					} else {
						"${base}-${$index.to_str()}"
					}
					Call(id, call)
				}
			}
			$events = $events.append(event)
		}
		$events
	}
}

decode : Str, AgentTurn.State, Storage.RouterEvent -> Try(List(Storage.TurnEvent), Str)
decode = |source, state, entry| match entry {
	ModelResponse(content) => {
		if !state.calls.is_empty() or state.outcome != Pending or state.round >= AgentTurn.round_limit {
			return Err("Unexpected router response")
		}
		replies = Json.parse(content).map_err(|_| "Invalid router response")?
		block = AgentTurn.block(state.round + 1, Ok(replies))?
		Ok(RouterLog.events_for(source, block))
	}
	ToolResult(content) => {
		result : Try({ call_id : Str, output : Str }, _)
		result = Json.parse(content)
		{ call_id, output } = result.map_err(|_| "Invalid router result")?
		match state.calls {
			[call, ..] if call.call_id == call_id => Ok([ToolResult({ call_event_id: call.event_id, output })])
			_ => Err("Unexpected router tool result")
		}
	}
	Inbox(content) => {
		if !state.calls.is_empty() {
			return Err("Unexpected router messages")
		}
		messages : Try(List(Storage.Message), _)
		messages = Json.parse(content)
		batch = messages.map_err(|_| "Invalid router messages")?
		Ok(batch.map(|message| Message(RouterLog.message_text(message))))
	}
}

expect {
	replies : List(OpenAI.Reply)
	replies = [ToolCall({ name: "repl", call_id: "a", arguments: "{}" })]
	response = ModelResponse(Json.to_str(replies))
	result = ToolResult(Json.to_str({ call_id: "a", output: "sent" }))
	match (RouterLog.resume("42", [], [response]), RouterLog.resume("42", [], [response, result])) {
		(Ok((_, RunTool(call))), Ok((saved, CheckMessages))) => {
			(_, next) = AgentTurn.update(saved, Messages([]))
			call.event_id == "42-1" and next == RequestModel(replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "sent")))
		}
		_ => False
	}
}

expect {
	a = { name: "repl", call_id: "a", arguments: "{}" }
	b = { name: "repl", call_id: "b", arguments: "{}" }
	replies : List(OpenAI.Reply)
	replies = [Text("checking"), ToolCall(a), ToolCall(b)]
	response = ModelResponse(Json.to_str(replies))
	first = ToolResult(Json.to_str({ call_id: "a", output: "one" }))
	second = ToolResult(Json.to_str({ call_id: "b", output: "two" }))
	run_a = RouterLog.resume("42", [], [response])
	run_b = RouterLog.resume("42", [], [response, first])
	wrong_order = RouterLog.resume("42", [], [response, second])
	match (run_a, run_b, wrong_order) {
		(Ok((_, RunTool(left))), Ok((_, RunTool(right))), Err(_)) => left.event_id == "42-1-1" and left.call_id == "a" and right.event_id == "42-1-2" and right.call_id == "b"
		_ => False
	}
}

expect {
	opening = { role: "user", content: "review everything" }
	correction = RouterLog.message_text({ role: "user", content: "only the parser" })
	call = { name: "repl", call_id: "assign", arguments: "{}" }
	match RouterLog.resume("42", [opening], []) {
		Ok((initial, CheckMessages)) => {
			(ready, _) = AgentTurn.update(initial, Messages([]))
			(proposed, accept) = AgentTurn.update(ready, ModelReplied(Ok([ToolCall(call)])))
			(interrupted, refresh) = AgentTurn.update(proposed, BlockChecked(Superseded))
			(_, retry) = AgentTurn.update(interrupted, Messages([correction]))
			match (accept, refresh, retry) {
				(AcceptBlock(_), CheckMessages, RequestModel(input)) => input == [OpenAI.message_item(opening), OpenAI.message_item({ role: "user", content: correction })]
				_ => False
			}
		}
		_ => False
	}
}

expect {
	replies : List(OpenAI.Reply)
	replies = []
	match RouterLog.resume("42", [], [ModelResponse(Json.to_str(replies))]) {
		Ok((answered, CheckMessages)) => {
			(_, finish) = AgentTurn.update(answered, Messages([]))
			finish == TryFinish("")
		}
		_ => False
	}
}

expect {
	replies : List(OpenAI.Reply)
	replies = [Text("all"), Text(" queued")]
	response = ModelResponse(Json.to_str(replies))
	correction = { role: "user", content: "only the parser" }
	summary = { role: "worker", content: "finished" }
	inbox = Inbox(Json.to_str([correction, summary]))
	match (RouterLog.resume("42", [], [response]), RouterLog.resume("42", [], [response, inbox])) {
		(Ok((answered, CheckMessages)), Ok((resumed, CheckMessages))) => {
			(_, finish) = AgentTurn.update(answered, Messages([]))
			(_, live) = AgentTurn.update(answered, Messages([RouterLog.message_text(correction), RouterLog.message_text(summary)]))
			(_, retry) = AgentTurn.update(resumed, Messages([]))
			match retry {
				RequestModel([_, _, user, worker]) => finish == TryFinish("all queued") and retry == live and user.?content == Ok(Json.to_str({ message: correction })) and worker.?content == Ok(Json.to_str({ message: summary }))
				_ => False
			}
		}
		_ => False
	}
}

expect {
	call = { name: "repl", call_id: "a", arguments: "{}" }
	bad : List(OpenAI.Reply)
	bad = [ToolCall(call), ToolCall(call)]
	(initial, _) = AgentTurn.init([], [])
	(ready, _) = AgentTurn.update(initial, Messages([]))
	(failed, refresh) = AgentTurn.update(ready, ModelReplied(Ok(bad)))
	(_, failure) = AgentTurn.update(failed, Messages([]))
	replayed = RouterLog.resume("42", [], [ModelResponse(Json.to_str(bad))])
	match (refresh, failure, replayed) {
		(CheckMessages, Fail(_), Err(_)) => True
		_ => False
	}
}

expect {
	replies : List(OpenAI.Reply)
	replies = [ToolCall({ name: "repl", call_id: "a", arguments: "{}" })]
	response = ModelResponse(Json.to_str(replies))
	result = ToolResult(Json.to_str({ call_id: "a", output: "ok" }))
	var $log = []
	while $log.len() < 126 {
		$log = $log.append(response).append(result)
	}
	last = RouterLog.resume("42", [], $log.append(response))
	limit = RouterLog.resume("42", [], $log.append(response).append(result))
	match (last, limit) {
		(Ok((_, RunTool(call))), Ok((saved, CheckMessages))) => {
			(_, cmd) = AgentTurn.update(saved, Messages([]))
			call.event_id == "42-64" and cmd == Fail("Agent turn round limit reached")
		}
		_ => False
	}
}
