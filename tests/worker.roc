app [main!] { core: "../src/core/main.roc", pf: platform "../platform/main.roc" }

import core.Storage
import core.WorkerAgent
import pf.File
import pf.Task
import pf.Stderr

session = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

main! = |args| {
	match args {
		[mode, dir] => match work!(mode, dir) {
			Ok({}) => 0
			Err(message) => {
				Stderr.line!(message)
				1
			}
		}
		_ => 1
	}
}

work! : Str, Str => Try({}, Str)
work! = |mode, dir| {
	db = Storage.open!(dir).map_err(Storage.error_message)?
	live = WorkerAgent.live("")
	effects : WorkerAgent.Effects
	effects = {
		initial_metadata: |_text| Ok({ title: "fixture", summary: "fixture" }),
		model: |input| if mode == "start" {
			Ok([
				Reasoning({ id: "r", encrypted_content: "opaque", summary: [] }),
				ToolCall({ call_id: "c", name: "codemode", arguments: Json.to_str({ source: "Workspace.read!(\"index.txt\")" }) }),
			])
		} else {
			match input {
				[_, reason, call, output] if reason.?encrypted_content == Ok("opaque") and call.?call_id == Ok("c") and output.?output == Ok("before") => Ok([Text("recovered answer")])
				_ => Err(InvalidResponse)
			}
		},
		tool: |workspace, identity, call| {
			run! = live.tool
			value = run!(workspace, identity, call)?
			if mode == "start" {
				File.write!("${dir}/ready", value).map_err(|e| e.detail)?
				Task.sleep!(60000)
			}
			Ok(value)
		},
	}
	if mode == "start" {
		source = db.append_user_message!("fixture").map_err(Storage.error_message)?
		queued = db.queue_route_for_source!(source, "ack", [{ session_id: session, create_session: True, text: "read", turn_id: "" }]).map_err(Storage.error_message)?
		match queued {
			[item] => WorkerAgent.run!(db, item, effects, |c| c.outcome)
			_ => Err("no input")
		}
	} else {
		match db.interrupted_turns!().map_err(Storage.error_message)? {
			[{ turn_id, .. }] => match db.worker_checkpoint!(turn_id).map_err(Storage.error_message)? {
				[state] => WorkerAgent.resume!(db, session, { turn_id, text: "read" }, state, effects, |c| c.outcome)
				_ => Err("no checkpoint")
			}
			_ => Err("no interrupted turn")
		}
	}
}
