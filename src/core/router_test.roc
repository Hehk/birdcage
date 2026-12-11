app [main!] { pf: platform "../../platform/main.roc", wire: "../codemode-protocol/main.roc" }
import pf.Stdout
import pf.File
import pf.Wasm
import pf.Sqlite
import pf.Task
import Codemode
import Storage
import RouterAgent
import WorkerAgent

# Resume an accepted call, then interrupt the final SQL commit.
recovery! = |db, dir| {
	message = "Start another session"
	id = db.append_user_message!(message).map_err(Storage.error_message)?
	# Trimming the model's source would change the journal key on replay.
	script = "snapshot = Tools.sessions_list!()?\n_ = Tools.create_session!(\"Another\")?\nOk(snapshot)\n"
	call = { name: "codemode", call_id: "same", arguments: Json.to_str({ source: script }) }
	RouterAgent.record!(db, id, Response([ToolCall(call)])).map_err(Storage.error_message)?
	runtime = RouterAgent.runtime(db, id, |_| Ok({}))
	original = runtime.run!("${id}-1", script)?
	inputs = db.source_inputs!(id).map_err(Storage.error_message)?
	if inputs.len() != 1 {
		return Err("Create did not queue its input before the router replied")
	}
	# Change the read result before reopening; recovery must use the original snapshot.
	other = db.append_user_message!("Other").map_err(Storage.error_message)?
	_ = db.create_worker!(other, "other", "Other").map_err(Storage.error_message)?
	reopened = Storage.open!(dir).map_err(Storage.error_message)?
	conn = Sqlite.open!("${dir}/sessions.sqlite3").map_err(Str.inspect)?
	Sqlite.exec!(conn, "CREATE TRIGGER reject_finish BEFORE INSERT ON chat_events WHEN NEW.router_turn_kind='turn_finished' BEGIN SELECT RAISE(ABORT,'stop'); END").map_err(Str.inspect)?
	failed = RouterAgent.run!(
		reopened,
		id,
		|_| Ok({}),
		|input| {
			item = input.last().map_err(|_| InvalidResponse)?
			if Ok(item.?output ?? "missing") != original {
				return Err(InvalidResponse)
			}
			Ok([Text("Queued after checking.")])
		},
	)
	if failed.is_ok() or reopened.source_inputs!(id).map_err(Storage.error_message)? != inputs {
		return Err("Router replay or rejected reply changed queued inputs")
	}
	Sqlite.exec!(conn, "DROP TRIGGER reject_finish").map_err(Str.inspect)?
	# Reopen with the older double-tagged responses and results, without asking the model again.
	Sqlite.exec!(conn, "UPDATE chat_events SET content=json_object(CASE router_turn_kind WHEN 'model_response' THEN 'Response' ELSE 'Result' END,json(content)) WHERE role='model' AND source_chat_event_id=${id}").map_err(Str.inspect)?
	Sqlite.close!(conn).map_err(Str.inspect)?
	upgraded = Storage.open!(dir).map_err(Storage.error_message)?
	RouterAgent.run!(upgraded, id, |_| Ok({}), |_| Err(InvalidResponse))?
	queued = reopened.source_inputs!(id).map_err(Storage.error_message)?
	if queued != inputs {
		return Err("Router recovery lost its read or generated assignment")
	}
	events = reopened.session_events!("router", "0", "100").map_err(Storage.error_message)?
	if !events.any(|e| e.turn_id == id and e.kind == "turn_finished" and e.content == "Queued after checking.") {
		return Err("Router turn did not finish with its final answer")
	}
	if queued.len() != 1 or !reopened.unrouted_content!(id).map_err(Storage.error_message)?.is_empty() {
		return Err("Committed route still pending")
	}
	RouterAgent.run!(reopened, id, |_| Ok({}), |_| Err(InvalidResponse))?
	if reopened.source_inputs!(id).map_err(Storage.error_message)? != queued {
		return Err("Duplicate assignment after route commit")
	}
	Ok({})
}

both_agents! = |db| {
	id = db.append_user_message!("Start two jobs").map_err(Storage.error_message)?
	RouterAgent.run!(
		db,
		id,
		|_| Ok({}),
		|input| {
			outputs = input.keep_if(|item| item.type == "function_call_output")
			if outputs.is_empty() {
				calls = ["one", "two"].map(|label| ToolCall({ name: "codemode", call_id: label, arguments: Json.to_str({ source: "Tools.create_session!(\"Same job\")" }) }))
				return Ok(calls)
			}
			if outputs.len() != 2 {
				return Err(InvalidResponse)
			}
			Ok([Text("Two jobs queued.")])
		},
	)?
	queued = db.source_inputs!(id).map_err(Storage.error_message)?
	match queued {
		[first, second] if first.session_id != second.session_id => {
			effects : WorkerAgent.Effects
			effects = {
				initial_metadata: |_| Ok({ title: "One", summary: "First job" }),
				model: |input| {
					if input.any(|item| (item.?output ?? "") == "ready") {
						return Ok([Text("Worker finished.")])
					}
					Ok([ToolCall({ name: "codemode", arguments: "{}", call_id: "worker" })])
				},
				tool: |_| Ok("ready"),
			}
			WorkerAgent.wake!(db, first.session_id, { ..effects, tool: |_| Err("journal unavailable") })?
			var $wait = 0.U64
			while !db.session_events!(first.session_id, "0", "100").map_err(Storage.error_message)?.any(|e| e.kind == "tool_call") {
				if $wait >= 200 {
					return Err("Worker did not reach the interrupted tool call")
				}
				Task.sleep!(5)
				$wait = $wait + 1
			}
			turn = db.interrupted_turns!().map_err(Storage.error_message)?.keep_if(|t| t.session_id == first.session_id).first().map_err(|_| "Worker lost the interrupted turn")?
			reopened = Storage.open!(db.sessions_directory()).map_err(Storage.error_message)?
			WorkerAgent.resume!(reopened, first.session_id, { turn_id: turn.turn_id, text: "one" }, effects)?
			events = db.session_events!(first.session_id, "0", "100").map_err(Storage.error_message)?
			if !events.any(|e| e.kind == "turn_finished" and e.content == "Worker finished.") {
				return Err("Worker did not finish after its tool result")
			}
		}
		_ => return Err("Router lost a call or reused a journal in a two-call round")
	}
	question = db.append_user_message!("Which one?").map_err(Storage.error_message)?
	RouterAgent.run!(db, question, |_| Ok({}), |_| Ok([Text("Which session?")]))?
	none = db.source_inputs!(question).map_err(Storage.error_message)?
	events = db.session_events!("router", "0", "100").map_err(Storage.error_message)?
	if !none.is_empty() or events.keep_if(|e| e.turn_id == question and e.kind == "turn_finished" and e.content == "Which session?").len() != 1 {
		return Err("Clarification did not finish a router turn")
	}
	Ok({})
}

router_failures! = |db| {
	id = db.append_user_message!("Try this job").map_err(Storage.error_message)?
	RouterAgent.run!(
		db,
		id,
		|_| Ok({}),
		|input| {
			outputs = input.keep_if(|item| item.type == "function_call_output")
			if outputs.is_empty() {
				source = "_ = Tools.send_to_session!(\"other\", \"Keep this\")?\ncrash \"stop\""
				return Ok([
					ToolCall({
						name: "codemode",
						call_id: "trap",
						arguments: Json.to_str({ source: source }),
					}),
					ToolCall({ name: "codemode", call_id: "bad-arguments", arguments: "{}" }),
				])
			}
			if !outputs.any(|item| item.?output == Ok("Error: expected {source: string}")) {
				return Err(InvalidResponse)
			}
			if !outputs.any(|item| (item.?output ?? "").contains("GuestTrapped")) {
				return Err(InvalidResponse)
			}
			Ok([Text("Job could not run.")])
		},
	)?
	events = db.session_events!("router", "0", "100").map_err(Storage.error_message)?
	queued = db.source_inputs!(id).map_err(Storage.error_message)?
	if queued.map(|q| q.session_id) != ["other"] {
		return Err("Script trap lost a successful send")
	}
	if !events.any(|e| e.turn_id == id and e.kind == "turn_finished" and e.content == "Job could not run.") {
		return Err("Guest failure did not reach a final reply")
	}
	Ok({})
}

immediate_wake! = |db, session| {
	id = db.append_user_message!("Send two messages").map_err(Storage.error_message)?
	effects : WorkerAgent.Effects
	effects = {
		initial_metadata: |_| Ok({ title: "Worker", summary: "Test" }),
		tool: |_| {
			var $wait = 0.U64
			while (db.source_inputs!(id) ?? []).len() < 2 and $wait < 400 {
				Task.sleep!(5)
				$wait = $wait + 1
			}
			Ok("tool finished")
		},
		model: |input| {
			match input {
				[.., result, second, third] if result.?output == Ok("tool finished") and second.?content == Ok("second") and third.?content == Ok("third") => Ok([Text("handled all three")])
				[.., first] if first.?content == Ok("first") => Ok([ToolCall({ name: "codemode", call_id: "pause", arguments: "{}" })])
				_ => Err(InvalidResponse)
			}
		},
	}
	wake! = |target| WorkerAgent.wake!(db, target, effects)
	RouterAgent.run!(
		db,
		id,
		wake!,
		|input| {
			outputs = input.keep_if(|item| item.type == "function_call_output")
			if outputs.is_empty() {
				return Ok([ToolCall({ name: "codemode", call_id: "start", arguments: Json.to_str({ source: "Tools.send_to_session!(\"${session}\", \"first\")" }) })])
			}
			if outputs.len() == 1 {
				var $wait = 0.U64
				while !(db.session_events!(session, "0", "100") ?? []).any(|e| e.kind == "tool_call") and $wait < 200 {
					Task.sleep!(5)
					$wait = $wait + 1
				}
				script = "_ = Tools.send_to_session!(\"${session}\", \"second\")?\nTools.send_to_session!(\"${session}\", \"third\")"
				return Ok([ToolCall({ name: "codemode", call_id: "follow", arguments: Json.to_str({ source: script }) })])
			}
			var $wait = 0.U64
			while $wait < 200 {
				events = db.session_events!(session, "0", "100").map_err(|_| InvalidResponse)?
				finished = events.keep_if(|e| e.kind == "turn_finished").map(|e| e.content)
				if finished == ["setup", "handled all three"] {
					return Ok([Text("Worker handled all three in one turn")])
				}
				Task.sleep!(5)
				$wait = $wait + 1
			}
			Err(InvalidResponse)
		},
	)?
	events = db.session_events!("router", "0", "200").map_err(Storage.error_message)?
	if events.any(|e| e.kind == "worker_update" or e.kind == "worker_summary") {
		return Err("Worker completion sent an unsolicited update")
	}
	if !events.any(|e| e.turn_id == id and e.content == "Worker handled all three in one turn") {
		return Err("Worker did not drain FIFO before the router finished")
	}
	Ok({})
}

summary! = |db, dir, session| {
	call = { name: "codemode", event_id: "777", call_id: "summary", arguments: Json.to_str({ source: "Tools.send_summary!(\"The menu is ready\")" }) }
	# Lose the first wake after the durable send. Replay must wake the same source.
	blocked! = WorkerAgent.live(db, "", session, |_| Err("queue full")).tool
	if blocked!(call) != Err("queue full") {
		return Err("Summary did not attempt to wake the router")
	}
	reopened = Storage.open!(dir).map_err(Storage.error_message)?
	events = reopened.session_events!("router", "0", "300").map_err(Storage.error_message)?
	pending = events.keep_if(|e| e.kind == "worker_summary")
	message = match pending {
		[entry] => entry.id
		_ => return Err("Expected one worker summary")
	}
	if !reopened.recoverable_sources!().map_err(Storage.error_message)?.contains(message) {
		return Err("Summary was not recoverable")
	}
	wake! = |id| RouterAgent.run!(
		reopened,
		id,
		|_| Ok({}),
		|input| {
			if !input.any(
				|item| {
					text = item.?content ?? ""
					text.contains("The menu is ready") and text.contains(session) and text.contains("\"role\":\"worker\"")
				},
			) {
				return Err(InvalidResponse)
			}
			Ok([Text("Your menu is ready.")])
		},
	)
	send! = WorkerAgent.live(reopened, "", session, wake!).tool
	if send!(call) != Ok(message) or send!(call) != Ok(message) {
		return Err("Replay lost the summary message ID")
	}
	after = reopened.session_events!("router", "0", "300").map_err(Storage.error_message)?
	if after.keep_if(|e| e.kind == "worker_summary").len() != 1 or after.keep_if(|e| e.turn_id == message and e.content == "Your menu is ready.").len() != 1 {
		return Err("Expected one summary and one router reply")
	}
	Ok({})
}

response_commit! = |storage, dir, session, claimed| {
	turn = claimed.turn_id
	call = { name: "codemode", call_id: "rollback-test", arguments: "{}" }
	prior = storage.turn_events!(turn).map_err(Storage.error_message)?
	conn = Sqlite.open!("${dir}/sessions.sqlite3").map_err(Str.inspect)?
	Sqlite.exec!(conn, "BEGIN IMMEDIATE").map_err(Str.inspect)?
	if storage.consume_messages!(session, turn) != Ok([]) {
		return Err("Empty correction check needed a write lock")
	}
	Sqlite.exec!(conn, "ROLLBACK").map_err(Str.inspect)?
	Sqlite.exec!(conn, "CREATE TRIGGER reject_call BEFORE INSERT ON worker_session_events WHEN NEW.kind='tool_call' BEGIN SELECT RAISE(ABORT,'stop'); END").map_err(Str.inspect)?
	failed = storage.accept_block!(session, turn, [Assistant("planning"), Call(call)])
	if failed.is_ok() or storage.turn_events!(turn).map_err(Storage.error_message)? != prior {
		return Err("A rejected batch left partial events")
	}
	Sqlite.exec!(conn, "DROP TRIGGER reject_call").map_err(Str.inspect)?
	reasoning = Reasoning("{\"id\":\"r1\",\"encrypted_content\":\"opaque\",\"summary\":[]}")
	match storage.accept_block!(session, turn, [reasoning, Assistant("planning"), Call(call)]).map_err(Storage.error_message)? {
		Accepted([entry]) => storage.finish_call!(session, turn, entry, "ready").map_err(Storage.error_message)?
		_ => return Err("Expected an accepted tool call")
	}
	# Lose the final commit after the model's answer is durable.
	Sqlite.exec!(conn, "CREATE TRIGGER reject_finish BEFORE INSERT ON worker_session_events WHEN NEW.kind='turn_finished' BEGIN SELECT RAISE(ABORT,'stop'); END").map_err(Str.inspect)?
	effects : WorkerAgent.Effects
	effects = {
		initial_metadata: |_| Err("Unexpected metadata request"),
		tool: |_| Err("Repeated a completed tool"),
		model: |input| match input {
			[.., message, thought, text, request, result] if message.?content == Ok(claimed.text) and thought.?encrypted_content == Ok("opaque") and text.?content == Ok("planning") and request.?call_id == Ok(call.call_id) and result.?output == Ok("ready") => Ok([Text("All "), Text("done.")])
			_ => Err(InvalidResponse)
		},
	}
	reopened = Storage.open!(dir).map_err(Storage.error_message)?
	if WorkerAgent.resume!(reopened, session, claimed, effects).is_ok() {
		return Err("Worker ignored the failed final commit")
	}
	Sqlite.exec!(conn, "DROP TRIGGER reject_finish").map_err(Str.inspect)?
	Sqlite.close!(conn).map_err(Str.inspect)?
	restarted = Storage.open!(dir).map_err(Storage.error_message)?
	WorkerAgent.resume!(restarted, session, claimed, { ..effects, model: |_| Err(InvalidResponse) })?
	events = restarted.session_events!(session, "0", "100").map_err(Storage.error_message)?
	if !events.any(|e| e.turn_id == turn and e.kind == "turn_finished" and e.content == "All done.") {
		return Err("Worker did not recover its committed answer")
	}
	Ok({})
}

main! = |args| {
	dir = args.last() ?? ""
	match test!(dir) {
		Ok({}) => 0
		Err(detail) => {
			_ = Stdout.line!(detail)
			1
		}
	}
}

run! : Storage, Str, U8, Str => Try(Str, Str)
run! = |db, id, round, source| {
	runtime = RouterAgent.runtime(db, id, |_| Ok({}))
	match runtime.run!("${id}-${round.to_str()}", source) {
		Ok(outcome) => outcome
		Err(detail) => Err(detail)
	}
}

platform_errors! = |dir| {
	path = "${dir}/small"
	match File.real_path!(path) {
		Err({ kind: NotFound, .. }) => {}
		_ => return Err("Missing real path was not reported as NotFound")
	}
	File.create_synced!(path, [1, 2]).map_err(Str.inspect)?
	match File.create_synced!(path, [3]) {
		Err({ kind: AlreadyExists, .. }) => {}
		_ => return Err("Exclusive create did not report a conflict")
	}
	match File.read_bytes!(path, 1) {
		Err({ kind: FileTooBig, .. }) => {}
		_ => return Err("Read ignored its size limit")
	}
	match File.shrink_synced!(path, 3) {
		Err({ kind: InvalidLength, .. }) => {}
		_ => return Err("Shrink did not reject an extension")
	}
	File.lock_until_exit!(path).map_err(Str.inspect)?
	match File.lock_until_exit!(path) {
		Err({ kind: AlreadyLocked, .. }) => {}
		_ => return Err("Contended lock was not reported as AlreadyLocked")
	}
	conn = Sqlite.open!(":memory:").map_err(Str.inspect)?
	stmt = Sqlite.prepare!(conn, "SELECT 1").map_err(Str.inspect)?
	Sqlite.finalize!(stmt).map_err(Str.inspect)?
	Sqlite.close!(conn).map_err(Str.inspect)?
	if Sqlite.step!(stmt) != Err(InvalidStatement) or Sqlite.exec!(conn, "SELECT 1") != Err(InvalidConnection) {
		return Err("Stale SQLite handles did not identify the invalid resource")
	}
	if Wasm.cancel!(0) != Err(InvalidResume) or Wasm.resume!(0, Ok("")) != Err(InvalidResume) {
		return Err("Unknown Wasm handle was not rejected")
	}
	Ok({})
}

tool_errors! = |db, source, session| {
	router = RouterAgent.runtime(db, source, |_| Ok({}))
	mixed = "_ = Tools.sessions_list!()?\nTools.sessions_read!(\"missing\", 0, 0)"
	if router.run!("901", mixed)? != Err("InvalidTurnCount") {
		return Err("Router did not propagate the turn count error")
	}
	custom = "match Tools.send_to_session!(\"missing\", \"hello\") { Err(SessionNotFound) => Err(UnknownWorker(7.U8)), _ => Ok(\"unexpected\") }"
	if router.run!("902", custom)? != Err("UnknownWorker(7)") {
		return Err("Router could not handle a tool error and return its own tag")
	}
	conn = Sqlite.open!("${db.sessions_directory()}/sessions.sqlite3").map_err(Str.inspect)?
	Sqlite.exec!(conn, "CREATE TRIGGER reject_worker BEFORE INSERT ON worker_sessions BEGIN SELECT RAISE(ABORT,'stop'); END").map_err(Str.inspect)?
	failure = router.run!("907", "match Tools.create_session!(\"test\") { Err(StorageFailed(detail)) => Ok(detail), _ => Err(Unexpected) }")?
	Sqlite.exec!(conn, "DROP TRIGGER reject_worker").map_err(Str.inspect)?
	Sqlite.close!(conn).map_err(Str.inspect)?
	match failure {
		Ok(detail) if !detail.is_empty() => {}
		_ => return Err("Router lost the storage error payload: ${Str.inspect(failure)}")
	}
	worker = Codemode.{ agent: Worker(session, |_| Ok({})), storage: db }
	read = "Tools.read!(\"new.txt\")"
	if worker.run!("903", read)? != Err("NotFound") {
		return Err("Missing file did not reach the worker as NotFound")
	}
	edit = "_ = Tools.write!(\"new.txt\", \"aaa\")?\nTools.edit!(\"new.txt\", \"aa\", \"b\")"
	if worker.run!("904", edit)? != Err("MultipleMatches") {
		return Err("Worker lost the ambiguous edit error")
	}
	if worker.run!("905", read)? != Ok("aaa") or worker.run!("903", read)? != Err("NotFound") {
		return Err("Replayed read did not retain the original error")
	}
	if worker.run!("906", "Tools.write!(\"huge\", \"x\".repeat(16384))")? != Err("RequestTooLarge") {
		return Err("Oversized tool request did not reach the worker as RequestTooLarge")
	}
	Ok({})
}

test! : Str => Try({}, Str)
test! = |dir| {
	_ = platform_errors!(dir)?
	db = Storage.open!(dir).map_err(Storage.error_message)?
	source = db.append_user_message!("Plan a menu").map_err(Storage.error_message)?
	_ = run!(db, source, 1, "_ = Tools.create_session!(\"Plan a menu\")?\nOk(\"Starting a menu.\")")?
	queued = db.source_inputs!(source).map_err(Storage.error_message)?
	input = queued.first().map_err(|_| "No new session")?
	listed = run!(db, source, 2, "Tools.sessions_list!()")?
	if !listed.contains(input.session_id) {
		return Err("List missed the new session")
	}
	search = run!(db, source, 3, "Tools.sessions_search!(\"MENU\")")?
	if !search.contains(input.session_id) {
		return Err("Search missed the session: ${search}")
	}
	split_source = db.append_user_message!("Dessert and a trip").map_err(Storage.error_message)?
	script = "_ = Tools.send_to_session!(\"${input.session_id}\", \"Dessert\")?\nTools.create_session!(\"Plan a trip\")"
	trip_id = run!(db, split_source, 4, script)?
	if run!(db, split_source, 4, script)? != trip_id {
		return Err("Replay changed the created session ID")
	}
	assignments = db.source_inputs!(split_source).map_err(Storage.error_message)?
	match assignments {
		[dessert, trip] if dessert.session_id == input.session_id and trip.session_id == trip_id and trip_id != input.session_id => {}
		_ => return Err("Missing split assignment")
	}
	claimed = db.claim_input!(input).map_err(Storage.error_message)?
	next = db.append_user_message!("Vegetarian").map_err(Storage.error_message)?
	_ = run!(db, next, 5, "Tools.send_to_session!(\"${input.session_id}\", \"Vegetarian\")")?
	if db.try_finish_turn!(input.session_id, claimed.turn_id, "Too early") != Ok(False) {
		return Err("Finished with unread messages")
	}
	if db.consume_messages!(input.session_id, claimed.turn_id) != Ok(["Dessert", "Vegetarian"]) {
		return Err("Missing or unordered session messages")
	}
	if db.try_finish_turn!(input.session_id, claimed.turn_id, "Done") != Ok(True) {
		return Err("Could not finish first turn")
	}
	tea = db.append_session_message!(input.session_id, "Tea").map_err(Storage.error_message)?
	queued_tea = db.source_inputs!(tea).map_err(Storage.error_message)?.first().map_err(|_| "Missing tea input")?
	active = db.claim_input!(queued_tea).map_err(Storage.error_message)?
	_ = response_commit!(db, dir, input.session_id, active)?
	second = run!(db, source, 6, "Tools.sessions_read!(\"${input.session_id}\", 1, 1)")?
	if !second.contains("Tea") or second.contains("Vegetarian") {
		return Err("Wrong turn window: ${second}")
	}
	first = run!(db, source, 7, "Tools.sessions_read!(\"${input.session_id}\", 0, 1)")?
	if !first.contains("Vegetarian") or !first.contains("Dessert") or first.contains("Tea") {
		return Err("First turn missing correction or includes next turn")
	}
	historical = run!(db, source, 8, "Tools.sessions_search!(\"GETARIA\")")?
	if !historical.contains(input.session_id) {
		return Err("Text search missed an earlier turn")
	}
	# Use an idle session with no older inputs.
	fresh_source = db.append_user_message!("Fresh worker").map_err(Storage.error_message)?
	fresh = run!(db, fresh_source, 1, "Tools.create_session!(\"Setup\")")?
	seed = db.source_inputs!(fresh_source).map_err(Storage.error_message)?.first().map_err(|_| "Missing seed")?
	started = db.claim_input!(seed).map_err(Storage.error_message)?
	_ = db.try_finish_turn!(fresh, started.turn_id, "setup").map_err(Storage.error_message)?
	_ = immediate_wake!(db, fresh)?
	_ = tool_errors!(db, source, fresh)?
	_ = summary!(db, dir, fresh)?
	_ = recovery!(db, dir)?
	_ = both_agents!(db)?
	_ = router_failures!(db)?
	changed = run!(db, source, 1, "Ok(\"different source\")")?
	if changed != "different source" {
		return Err("Changed source reused the first program's journal")
	}
	worker_call = "Tools.read!(\"menu.txt\")"
	router_call = "Tools.sessions_search!(\"menu\")"
	padding = " ".repeat(16384 - worker_call.to_utf8().len())
	at_limit = "${worker_call}${padding}"
	if !Codemode.compile!(Worker, at_limit).is_ok() {
		return Err("Worker could not compile a valid 16 KiB program")
	}
	for invalid in [" \t\n", "${at_limit} "] {
		match Codemode.compile!(Worker, invalid) {
			Err(CompilationFailure(_)) => {}
			_ => return Err("Expected empty or oversized source to fail compilation")
		}
	}
	for (agent, forbidden) in [(Router, "Tools.sessions_query!(\"SELECT 1\")"), (Worker, router_call), (Router, worker_call), (Router, "Tools.send_summary!(\"done\")"), (Router, "Tools.correct_session!(\"id\", \"turn\", \"text\")")] {
		match Codemode.compile!(agent, forbidden) {
			Err(CompilationFailure(detail)) => {
				if !detail.contains(forbidden) {
					return Err("Missing compiler diagnostic: ${detail}")
				}
			}
			_ => return Err("Expected ${Str.inspect(agent)} to reject ${forbidden} at compile time")
		}
	}
	Ok({})
}
