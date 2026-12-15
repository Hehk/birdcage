import AgentSession
import Conversation
import OpenAI
import Storage

RouterLog := [].{
	message_text : Storage.Message -> Str
	message_text = |message| Json.to_str({ message: message })

	resume : Str, List(Storage.Message), List(Storage.RouterEvent) -> Try(Conversation, Str)
	resume = |source, messages, log| {
		var $conversation = Conversation.init(messages)
		for entry in log {
			events = decode(source, $conversation, entry)?
			$conversation = $conversation.apply(events)?
		}
		Ok($conversation)
	}

	# REPL journals use source-round, with a suffix only for multi-call blocks.
	call_ids : Str, Conversation.Block -> List(Storage.CallId)
	call_ids = |source, block| {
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
		if $count == 1 {
			return [RouterCall(base)]
		}
		var $ids = []
		while $ids.len() < $count {
			$ids = $ids.append(RouterCall("${base}-${($ids.len() + 1).to_str()}"))
		}
		$ids
	}
}

decode : Str, Conversation, Storage.RouterEvent -> Try(List(Storage.TurnEvent), Str)
decode = |source, conversation, entry| match entry {
	ModelResponse(content) => {
		if !conversation.calls.is_empty() or conversation.answer != Pending or conversation.round >= AgentSession.round_limit {
			return Err("Unexpected router response")
		}
		replies = Json.parse(content).map_err(|_| "Invalid router response")?
		block = Conversation.block(conversation.round + 1, Ok(replies))?
		Conversation.committed_events(block, RouterLog.call_ids(source, block))
	}
	ToolResult(content) => {
		result : Try({ call_id : Str, output : Str }, _)
		result = Json.parse(content)
		{ call_id, output } = result.map_err(|_| "Invalid router result")?
		match conversation.calls {
			[call, ..] if call.call_id == call_id => Ok([ToolResult({ call_event_id: call.event_id, output })])
			_ => Err("Unexpected router tool result")
		}
	}
	Inbox(content) => {
		if !conversation.calls.is_empty() {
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
		(Ok(calling), Ok(saved)) => {
			(running, work) = AgentSession.init(42, calling, [])
			(saving, _) = AgentSession.update(running, ToolCompleted(running.request, Ok("sent")))
			(live, next) = AgentSession.update(saving, Committed(ResultSaved))
			match work {
				[Launch(_, Tool(call))] => call.event_id == RouterCall("42-1") and live.conversation == saved and next == [Launch(live.request, Model(saved.input))] and saved.input == replies.map(OpenAI.replay_item).append(OpenAI.tool_output("a", "sent"))
				_ => False
			}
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
		(Ok(Conversation.{ calls: [left, ..], .. }), Ok(Conversation.{ calls: [right], .. }), Err(_)) => left.event_id == RouterCall("42-1-1") and left.call_id == "a" and right.event_id == RouterCall("42-1-2") and right.call_id == "b"
		_ => False
	}
}

expect {
	opening = { role: "user", content: "review everything" }
	correction = RouterLog.message_text({ role: "user", content: "only the parser" })
	call = { name: "repl", call_id: "assign", arguments: "{}" }
	match RouterLog.resume("42", [opening], []) {
		Ok(initial) => {
			(ready, _) = AgentSession.init(42, initial, [])
			message = { id: 43, role: "user", content: "only the parser" }
			(interrupted, _) = AgentSession.update(ready, Received(message))
			(attaching, writes) = AgentSession.update(interrupted, ModelReplied(ready.request, Ok([ToolCall(call)])))
			(retry, work) = AgentSession.update(attaching, Committed(Messages([correction])))
			input = [OpenAI.message_item(opening), OpenAI.message_item({ role: "user", content: correction })]
			writes == [Commit(Attach([message]))] and work == [Launch(retry.request, Model(input))]
		}
		Err(_) => False
	}
}

expect {
	match RouterLog.resume("42", [], [ModelResponse("[]")]) {
		Ok(answered) => answered.answer == Answer("")
		Err(_) => False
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
		(Ok(answered), Ok(resumed)) => {
			live = answered.apply([Message(RouterLog.message_text(correction)), Message(RouterLog.message_text(summary))])
			match resumed.input {
				[_, _, user, worker] => answered.answer == Answer("all queued") and resumed.answer == Pending and Ok(resumed) == live and user.?content == Ok(Json.to_str({ message: correction })) and worker.?content == Ok(Json.to_str({ message: summary }))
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
	(ready, _) = AgentSession.init(42, Conversation.init([]), [])
	(_, failure) = AgentSession.update(ready, ModelReplied(ready.request, Ok(bad)))
	replayed = RouterLog.resume("42", [], [ModelResponse(Json.to_str(bad))])
	failure == [Commit(Fail("Invalid tool call"))] and replayed == Err("Invalid tool call")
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
		(Ok(Conversation.{ calls: [call], .. }), Ok(saved)) => {
			(_, next) = AgentSession.init(42, saved, [])
			call.event_id == RouterCall("42-64") and next == [Commit(Fail("Agent turn round limit reached"))]
		}
		_ => False
	}
}
