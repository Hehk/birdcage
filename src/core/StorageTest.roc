app [main!] { pf: platform "../../platform/webserver/main.roc" }

import pf.File
import pf.Stderr
import Storage

main! : List(Str) => I32
main! = |_args| match run!() {
	Ok({}) => 0
	Err(detail) => {
		Stderr.line!("Storage test: ${detail}")
		1
	}
}

run! = || {
	directory = File.temp_dir!("/tmp/birdcage-storage-test-").map_err(|_| "could not create temp directory")?
	result = test!(directory)
	File.remove_tree!(directory).map_err(|_| "could not remove temp directory")?
	result
}

test! = |directory| {
	with_storage!(directory, Latest, |_| Ok({}))?
	legacy = with_storage!(directory, DownTo(2), legacy_history!)?
	with_storage!(
		directory,
		Latest,
		|db| {
			legacy!(db, legacy)?
			compaction!(db)
		},
	)
}

with_storage! = |directory, target, action!| {
	db = Storage.open!(directory, target).map_err(Storage.error_message)?
	outcome = action!(db)
	db.close!().map_err(Storage.error_message)?
	outcome
}

check = |yes, detail| if yes {
	Ok({})
} else {
	Err(detail)
}

record! = |db, event| db.record!(event).map_err(Storage.error_message)

open_turn! = |db, session_id, content| {
	_ = record!(db, UserReceived({ session_id, content }))?
	db.open_turn!(session_id).map_err(Storage.error_message)
}

append! = |db, session, turn, batch| match db.append_events!(session, turn, batch).map_err(Storage.error_message)? {
	Appended(rows) => rows.last().map_ok(|row| row.id).map_err(|_| "no events appended")
	AlreadyClosed => Err("unexpected closed turn")
}

answer = |content| Response({ input_tokens: None, reasoning_omitted: False }, [Reply(Assistant(content, FinalAnswer)), Succeeded])

user = |content| Message({ role: User, content })

compaction! : Storage => Try({}, Str)
compaction! = |db| {
	session_id = "router"
	_ = record!(db, SessionCreated({ session_id, kind: Router, title: None }))?
	a = open_turn!(db, session_id, "A")?
	_ = record!(db, DirectSubmitted({ session_id, to: "worker", content: "deferred" }))?
	end_a = append!(db, session_id, a.id, answer("answer A"))?

	b = open_turn!(db, session_id, "B")?
	call = { call_id: "b", tool: Repl({ source: "1" }) }
	call_id = append!(db, session_id, b.id, Response({ input_tokens: Some(100), reasoning_omitted: False }, [Reply(ToolCall(call))]))?
	result_b = append!(db, session_id, b.id, Step(Result(call_id, "tool output B")))?
	end_b = append!(db, session_id, b.id, Response({ input_tokens: Some(200), reasoning_omitted: True }, [Reply(Assistant("answer B", FinalAnswer)), Succeeded]))?
	c = open_turn!(db, session_id, "C")?
	check(c.input_tokens == Some(200), "expected the latest accepted token count")?

	first = db.compaction_input!(session_id, c.id).map_err(Storage.error_message)?
	check(first.through_id == end_a, "C cut: expected A's end (${end_a.to_str()}), got ${first.through_id.to_str()}")?
	check(first.summary == None and first.events == [user("A"), Assistant("answer A", FinalAnswer), Finished(Ok({}))], "C candidate must contain only A, without its deferred delivery")?
	check(first.reasoning_omitted, "C candidate must use the latest accepted reasoning flag")?
	db.rebuild!().map_err(Storage.error_message)?
	check(db.compaction_input!(session_id, c.id) == Ok(first), "rebuild changed the accepted fallback input")?

	checkpoint = |through_id| ContextCompacted({ session_id, through_id, summary: "summary A" })
	check(db.record!(checkpoint(result_b)) == Err(InvalidCompactionBoundary(result_b)), "accepted B's tool result as C's cutoff")?
	check(db.record!(checkpoint(end_b)) == Err(InvalidCompactionBoundary(end_b)), "accepted B's end as C's cutoff")?
	_ = record!(db, checkpoint(end_a))?
	check(db.record!(checkpoint(end_a)) == Err(InvalidCompactionBoundary(end_a)), "accepted a duplicate cutoff")?

	preserved = [
		Message({ role: Direct, content: "deferred" }),
		user("B"),
		Call(call_id, call),
		ToolResult({ call_event_id: call_id, output: "tool output B" }),
		Assistant("answer B", FinalAnswer),
		Finished(Ok({})),
	]
	saved = db.open_turn!(session_id).map_err(Storage.error_message)?
	check(saved.id == c.id and saved.summary == Some("summary A") and saved.messages.map(|row| row.item) == preserved.append(user("C")), "checkpoint must retain the delivery, all of B exactly once, and C's opening")?
	check(saved.input_tokens == None, "checkpoint must consume the accepted input")?
	db.rebuild!().map_err(Storage.error_message)?
	replayed = db.open_turn!(session_id).map_err(Storage.error_message)?
	check(replayed == saved, "rebuild changed the checkpoint projection")?

	_ = append!(db, session_id, c.id, answer("answer C"))?
	d = open_turn!(db, session_id, "D")?
	next = db.compaction_input!(session_id, d.id).map_err(Storage.error_message)?
	check(next == { through_id: end_b, summary: Some("summary A"), events: preserved, reasoning_omitted: False }, "D candidate must cut at B's end with the prior summary, delivery, and all of B")
}

legacy_history! = |db| {
	session_id = "worker"
	_ = record!(db, SessionCreated({ session_id, kind: Worker, title: None }))?
	opening_id = record!(db, UserReceived({ session_id, content: "legacy A" }))?
	a = record!(db, TurnStarted({ session_id, input_id: opening_id }))?
	_ = append!(db, session_id, a, Step(Reply(Assistant("answer A", FinalAnswer))))?
	end_id = append!(db, session_id, a, Step(Succeeded))?
	input_id = record!(db, UserReceived({ session_id, content: "legacy B" }))?
	_ = record!(db, TurnStarted({ session_id, input_id }))?
	Ok({ opening_id, end_id })
}

legacy! : Storage, { opening_id : I64, end_id : I64 } => Try({}, Str)
legacy! = |db, { opening_id, end_id }| {
	session_id = "worker"
	b = db.open_turn!(session_id).map_err(Storage.error_message)?
	opening = { through_id: opening_id, summary: None, events: [user("legacy A")], reasoning_omitted: True }
	check(db.compaction_input!(session_id, b.id) == Ok(opening), "upgraded session can only cut at A's confirmed opening and must assume omitted reasoning")?
	db.rebuild!().map_err(Storage.error_message)?
	check(db.compaction_input!(session_id, b.id) == Ok(opening), "rebuild changed the pre-0003 input or reasoning fallback")?
	checkpoint = |through_id| ContextCompacted({ session_id, through_id, summary: "legacy summary" })
	check(db.record!(checkpoint(end_id)) == Err(InvalidCompactionBoundary(end_id)), "the closing event is not a confirmed legacy input")?
	_ = record!(db, checkpoint(opening_id))?
	db.rebuild!().map_err(Storage.error_message)?
	saved = db.open_turn!(session_id).map_err(Storage.error_message)?
	check(saved.summary == Some("legacy summary") and saved.messages.map(|row| row.item) == [Assistant("answer A", FinalAnswer), Finished(Ok({})), user("legacy B")], "rebuild must replay the legacy checkpoint and keep A's answer")?

	end_b = append!(db, session_id, b.id, Step(Succeeded))?
	c = open_turn!(db, session_id, "C")?
	check(db.compaction_input!(session_id, c.id) == Err(CompactionUnavailable), "legacy fallback must not be reused after a checkpoint")?
	_ = append!(db, session_id, c.id, answer("answer C"))?
	d = open_turn!(db, session_id, "D")?
	candidate = { through_id: end_b, summary: Some("legacy summary"), events: [Assistant("answer A", FinalAnswer), Finished(Ok({})), user("legacy B"), Finished(Ok({}))], reasoning_omitted: False }
	check(db.compaction_input!(session_id, d.id) == Ok(candidate), "a normal accepted input must replace the reasoning fallback")?
	db.rebuild!().map_err(Storage.error_message)?
	check(db.compaction_input!(session_id, d.id) == Ok(candidate), "rebuild must preserve the accepted reasoning flag")
}
