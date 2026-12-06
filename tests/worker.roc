app [main!] { core: "../src/core/main.roc", pf: platform "../platform/main.roc" }

import core.Codemode
import pf.Runner
import pf.Stdout
import core.Storage
import core.WorkerAgent
import pf.File
import pf.Task
import pf.Stderr

session = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

main! = |args| {
	match args {
		["description"] => {
			Stdout.line!(Codemode.definition.description)
			0
		}
		[mode, workspace, identity, body] => match fixture!(mode, workspace, identity, body) {
			Ok(value) => {
				Stdout.line!(value)
				0
			}
			Err(detail) => {
				Stderr.line!(detail)
				1
			}
		}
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

fixture! : Str, Str, Str, Str => Try(Str, Str)
fixture! = |mode, workspace, identity, body| {
	if mode == "stop-before-reply" {
		{ handle, .. } = Runner.open!(workspace, identity, body)?
		path = match Runner.next!(handle)? {
			Read(p) => p
			_ => return Err("Expected read")
		}
		value = File.read_beneath!(workspace, path).map_err(|error| error.detail)?
		Runner.append!(handle, Json.to_str({ tool_result: { ok: value } }))?
		File.write!("${workspace}/ready", "").map_err(|error| error.detail)?
		Task.sleep!(60000)
		Runner.close!(handle)
		return Err("not killed")
	}
	if mode == "live" {
		return Codemode.run!(workspace, identity, { name: "codemode", arguments: Json.to_str({ source: body }), call_id: identity })
	}
	Codemode.execute!(
		workspace,
		identity,
		body,
		|operation| {
			path = match operation {
				Read(p) => p
				Call(_) => return Err("Expected read")
			}
			File.append!("${workspace}/trace", "${path}\n").map_err(|error| error.detail)?
			if mode == "sequence" {
				match File.read!("${workspace}/trace") {
					Ok("x\n") => Ok("first")
					_ => Err("gone")
				}
			} else {
				File.read_beneath!(workspace, path).map_err(|error| error.detail)
			}
		},
	)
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
				ToolCall({ call_id: "c", name: "codemode", arguments: Json.to_str({ source: "Tools.read!(\"index.txt\")" }) }),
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
