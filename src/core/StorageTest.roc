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
	db = Storage.open!(directory, Latest).map_err(Storage.error_message)?
	outcome = cases!(db)
	db.close!().map_err(Storage.error_message)?
	outcome
}

cases! = |db| {
	compaction!(db)?
	legacy!(db)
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

answer = |content| Response(None, [Reply(Assistant(content, FinalAnswer)), Succeeded])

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
	call_id = append!(db, session_id, b.id, Response(None, [Reply(ToolCall(call))]))?
	result_b = append!(db, session_id, b.id, Step(Result(call_id, "tool output B")))?
	end_b = append!(db, session_id, b.id, answer("answer B"))?
	c = open_turn!(db, session_id, "C")?

	first = db.compaction_input!(session_id, c.id).map_err(Storage.error_message)?
	check(first.through_id == end_a, "C cut: expected A's end (${end_a.to_str()}), got ${first.through_id.to_str()}")?
	check(first.summary == None and first.events == [user("A"), Assistant("answer A", FinalAnswer), Finished(Ok({}))], "C candidate must contain only A, without its deferred delivery")?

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
	db.rebuild!().map_err(Storage.error_message)?
	replayed = db.open_turn!(session_id).map_err(Storage.error_message)?
	check(replayed == saved, "rebuild changed the checkpoint projection")?

	_ = append!(db, session_id, c.id, answer("answer C"))?
	d = open_turn!(db, session_id, "D")?
	next = db.compaction_input!(session_id, d.id).map_err(Storage.error_message)?
	check(next == { through_id: end_b, summary: Some("summary A"), events: preserved }, "D candidate must cut at B's end with the prior summary, delivery, and all of B")
}

legacy! = |db| {
	session_id = "worker"
	_ = record!(db, SessionCreated({ session_id, kind: Worker, title: None }))?
	a = open_turn!(db, session_id, "legacy A")?
	end_a = append!(db, session_id, a.id, Step(Succeeded))?
	b = open_turn!(db, session_id, "legacy B")?
	opening = db.compaction_input!(session_id, b.id).map_err(Storage.error_message)?
	check(opening.through_id == a.input_id and opening.events == [user("legacy A")], "single legacy turn can only give up its opening")?
	_ = append!(db, session_id, b.id, Step(Succeeded))?
	c = open_turn!(db, session_id, "legacy C")?
	candidate = db.compaction_input!(session_id, c.id).map_err(Storage.error_message)?
	check(candidate == { through_id: end_a, summary: None, events: [user("legacy A"), Finished(Ok({}))] }, "legacy C candidate must cut at A's end without accepted-input markers")
}
