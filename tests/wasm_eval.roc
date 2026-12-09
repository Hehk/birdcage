app [main!] { core: "../src/core/main.roc", pf: platform "../platform/main.roc" }

import "read_fixture.roc-body" as body : Str
import pf.File
import pf.Stderr
import pf.Wasm
import core.Codemode
import core.CodemodeEval

main! = |args| {
	match (args.get(0), args.get(1)) {
		(Ok(path), Ok(directory)) => match Wasm.compile!(body) {
			Ok(bundle) => {
				if run!(bundle, path, True) == Ok(Ok("Read ${path}")) and
					run!(bundle, path, False) == Ok(Err("Missing ${path}")) and
						check_cancel!(bundle) == Ok({}) and check_invalid!() and check_abort!(bundle) and check_journal!(bundle) and check_file!(directory) == Ok(True) and check_tools!(directory) == Ok(True) {
					0
				} else {
					Stderr.line!("Wasm continuation test failed")
					1
				}
			}
			Err(diagnostic) => {
				Stderr.line!(diagnostic)
				1
			}
		}
		_ => 1
	}
}

check_invalid! = || match Wasm.compile!("Tools.no_such_tool!()") {
	Err(diagnostic) => diagnostic.contains("no_such_tool")
	Ok(_) => False
}

run! = |bundle, next_path, found| {
	CodemodeEval.run!(
		bundle,
		|tool| match tool {
			Read({ path: "index.txt" }) => Ok(Ok(next_path))
			Read({ path }) if path == next_path => {
				if found {
					Ok(Ok("Read ${path}"))
				} else {
					Ok(Err("Missing ${path}"))
				}
			}
			_ => Err("Unexpected tool request")
		},
	)
}

check_abort! = |bundle| {
	# Repeated aborts must not exhaust the platform's suspended invocations.
	var $attempt = 0.U8
	while $attempt < 40 {
		$attempt = $attempt + 1
		result = CodemodeEval.run!(bundle, |_tool| Err("Dispatch failed"))
		if result != Err("Dispatch failed") {
			return False
		}
	}
	True
}

check_journal! = |bundle| {
	first = "{\"v\":1,\"ok\":true,\"text\":\"saved.txt\"}\n"
	second = "{\"v\":1,\"ok\":false,\"text\":\"was missing\"}\n"
	replayed = CodemodeEval.run_journaled!(bundle, "${first}${second}", |_line| Err("Unexpected append"), |_tool| Err("Unexpected dispatch"))
	extended = CodemodeEval.run_journaled!(
		bundle,
		first,
		|line| {
			row : Try({ v : U8, ok : Bool, text : Str }, _)
			row = Json.parse(line)
			if line.ends_with("\n") and row == Ok({ v: 1, ok: False, text: "was missing" }) {
				Ok({})
			} else {
				Err("Wrong appended outcome")
			}
		},
		|tool| match tool {
			Read({ path: "saved.txt" }) => Ok(Err("was missing"))
			_ => Err("Replay dispatched the first read")
		},
	)
	failed = CodemodeEval.run_journaled!(
		bundle,
		"",
		|_line| Err("Sync failed"),
		|tool| match tool {
			Read({ path: "index.txt" }) => Ok(Ok("saved.txt"))
			_ => Err("Guest resumed after sync failure")
		},
	)
	unused = CodemodeEval.run_journaled!(bundle, "${first}${second}${second}", |_line| Err("Unexpected append"), |_tool| Err("Unexpected dispatch"))
	replayed == Ok(Err("was missing")) and extended == Ok(Err("was missing")) and
		failed == Err("Sync failed") and unused == Err("Guest finished before consuming the journal")
}

check_file! = |directory| {
	interrupted = CodemodeEval.run_pinned!(
		directory,
		body,
		|tool| match tool {
			Read({ path: "index.txt" }) => Ok(Ok("saved.txt"))
			_ => Err("Interrupted before second outcome")
		},
	)
	continued = CodemodeEval.run_pinned!(
		directory,
		"Tools.no_such_tool!()",
		|tool| match tool {
			Read({ path: "saved.txt" }) => Ok(Err("was missing"))
			_ => Err("Re-dispatched first read")
		},
	)
	replayed = CodemodeEval.run_pinned!(directory, "Tools.no_such_tool!()", |_tool| Err("Re-dispatched completed read"))
	orphan_dir = "${directory}/orphan"
	_ = File.create_dir_all!(orphan_dir).map_err(|error| error.detail)?
	_ = File.create_synced!("${orphan_dir}/codemode.jsonl", []).map_err(|error| error.detail)?
	orphan = CodemodeEval.run_pinned!(orphan_dir, body, |_tool| Err("Dispatched without a bundle"))
	Ok(
		interrupted == Err("Interrupted before second outcome") and continued == Ok(Err("was missing")) and replayed == continued and
			orphan == Err("Journal exists without its Wasm bundle"),
	)
}

check_tools! = |directory| {
	workspace = "${directory}/workspace"
	_ = File.create_dir_all!(workspace).map_err(|error| error.detail)?
	source =
		\\_ = Tools.write!("note.txt", "before")?
		\\_ = Tools.edit!("note.txt", "before", "after")?
		\\Tools.bash!("printf x >> count; cat note.txt; printf '!' >&2; exit 7")
	call = { name: "codemode", call_id: "fixture", arguments: Json.to_str({ source: source }) }
	first = Codemode.run!(workspace, "1", call)?
	replay = Codemode.run!(workspace, "1", call)?
	count = File.read_synced_text!("${workspace}/count", 10).map_err(|error| error.detail)?
	Ok(first == "exit status: 7\nafter!" and replay == first and count == "x")
}

check_cancel! = |bundle| {
	match Wasm.eval!(bundle)? {
		Next(first) => match Wasm.resume!(first.resume, Ok("next.txt"))? {
			Next(second) => {
				old = Wasm.cancel!(first.resume)
				_ = Wasm.cancel!(second.resume)?
				if old == Err("InvalidResume") and Wasm.resume!(second.resume, Ok("late")) == Err("InvalidResume") {
					Ok({})
				} else {
					Err("Accepted a stale resume handle")
				}
			}
			Done(_) => Err("Expected a second tool request")
		}
		Done(_) => Err("Expected a tool request")
	}
}
