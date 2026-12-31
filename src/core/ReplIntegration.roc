app [main!] { pf: platform "../../platform/webserver/main.roc", wire: "../repl-protocol/main.roc" }

import pf.File
import pf.Stderr
import pf.Wasm
import Repl
import Storage

main! : List(Str) => I32
main! = |args| match run!(args) {
	Ok({}) => 0
	Err(detail) => {
		Stderr.line!(detail)
		1
	}
}

run! : List(Str) => Try({}, Str)
run! = |args| match args {
	[phase, workspace] => {
		storage = Storage.open!(workspace, Latest).map_err(Storage.error_message)?
		result = match phase {
			"seed" => seed!(storage, workspace)
			"record" => record!(storage, workspace)
			"replay" => replay!(storage, workspace)
			"missing" => refuse!(storage, workspace, "InterpreterArchiveMissing")
			"mismatched" => refuse!(storage, workspace, "InterpreterArchiveMismatch")
			_ => Err("Invalid phase")
		}
		storage.close!().map_err(Storage.error_message)?
		result
	}
	_ => Err("Expected phase and workspace")
}

worker_source =
	\\_ = Tools.write!("note", "original")?
	\\Tools.read!("note")

router_source = "Tools.send_to_session!(\"child\", \"hello\")"

seed! = |storage, workspace| {
	for (name, kind, id) in [("worker", Worker, 1.I64), ("router", Router, 2.I64), ("legacy", Worker, 3.I64), ("pending", Worker, 4.I64)] {
		event = storage.record!(SessionCreated({ session_id: name, kind, title: None })).map_err(Storage.error_message)?
		check(event == id, "Unexpected fixture event ID")?
	}
	worker = Repl.{ agent: Worker, workspace, storage, send: |_| Err("Unexpected worker send") }
	check(worker.run!(3, "Tools.write!(\"legacy-note\", \"initial\")") == Ok(Ok("Wrote legacy-note")), "Default direct program didn't run")?
	match storage.repl_program!(3).map_err(Storage.error_message)? {
		Some({ bundle }) => check(bundle.take_first(4) == [0, 97, 115, 109], "Expected a direct Wasm module")
		None => Err("Missing direct module")
	}
}

record! = |storage, workspace| {
	worker = Repl.{ agent: Worker, workspace, storage, send: |_| Err("Unexpected worker send") }
	router = Repl.{
		agent: Router,
		workspace,
		storage,
		send: |request| match request {
			To({ to, content }) if to == "child" and content == "hello" => {
				File.replace_beneath!(workspace, "sent", content).map_err(Str.inspect)?
				Ok("message id")
			}
			_ => Err("Unexpected router send")
		},
	}
	check(worker.run!(1, worker_source) == Ok(Ok("original")), "Worker didn't read its write")?
	check(router.run!(2, router_source) == Ok(Ok("message id")), "Router didn't send")?
	check(File.read_beneath!(workspace, "sent", 16) == Ok("hello"), "Router send was not dispatched")?
	for id in [1.I64, 2.I64] {
		match storage.repl_program!(id).map_err(Storage.error_message)? {
			Some({ bundle }) => check(bundle.len() < 128 and bundle.take_first(4) == "BCRI".to_utf8(), "Expected a compact interpreter recipe")?
			None => return Err("Missing recipe")
		}
	}
	File.replace_beneath!(workspace, "legacy-note", "changed").map_err(Str.inspect)?
	check(worker.run!(3, "Ok(\"unused\")") == Ok(Ok("Wrote legacy-note")), "Legacy module didn't replay under interpreter mode")?
	check(File.read_beneath!(workspace, "legacy-note", 16) == Ok("changed"), "Legacy write was repeated")?
	pending = Wasm.prepare_interpreter!(0, worker_source)?
	match Wasm.eval!(pending, { namespace: "birdcage_v1", name: "call_tool" }, 0).map_err(Str.inspect)? {
		Next({ resume, .. }) => {
			Wasm.cancel!(resume).map_err(Str.inspect)?
			check(Wasm.resume!(resume, Ok("unused")) == Err(InvalidResume), "Cancelled token could be resumed")?
		}
		Done(_) => return Err("Expected a suspended invocation to cancel")
	}
	storage.save_repl_program!(4, worker_source, pending).map_err(Storage.error_message)
}

replay! = |storage, workspace| {
	worker = Repl.{ agent: Worker, workspace, storage, send: |_| Err("Unexpected worker send") }
	router = Repl.{ agent: Router, workspace, storage, send: |_| Err("Router send was dispatched during replay") }
	File.replace_beneath!(workspace, "note", "changed").map_err(Str.inspect)?
	check(worker.run!(1, "Ok(\"ignored\")") == Ok(Ok("original")), "Worker reply wasn't replayed")?
	check(File.read_beneath!(workspace, "note", 16) == Ok("changed"), "Worker write was repeated")?
	check(router.run!(2, router_source) == Ok(Ok("message id")), "Router reply wasn't replayed")?
	match router.run!(4, worker_source) {
		Err(detail) => check(detail.contains("InterpreterRoleMismatch"), detail)
		Ok(_) => Err("Wrong-role replay was accepted")
	}
}

refuse! = |storage, workspace, expected| {
	worker = Repl.{ agent: Worker, workspace, storage, send: |_| Err("Unexpected worker send") }
	match worker.run!(4, worker_source) {
		Err(detail) => check(detail.contains(expected), detail)?
		Ok(_) => return Err("Unverified interpreter accepted a pending recipe")
	}
	check(File.read_beneath!(workspace, "note", 16) == Ok("changed"), "Pending write ran without a verified interpreter")
}

check = |condition, detail| if condition {
	Ok({})
} else {
	Err(detail)
}
