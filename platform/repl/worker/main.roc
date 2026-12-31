platform "WorkerRepl"
	requires {
		main! : {} => Try(Str, _)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted {
		"bc_bash": Tools.bash!,
		"bc_edit": Tools.edit!,
		"bc_read": Tools.read!,
		"bc_send_summary": Tools.send_summary!,
		"bc_write": Tools.write!,
	}
	targets: {
		wasm32: {
			inputs: ["host.wasm", app],
			exports: ["run"],
			maximum_memory: 4194304,
			initial_stack_size: 65536,
		},
	}

import Tools

run! : {} => Try(Str, Str)
run! = |input| main!(input).map_err(Str.inspect)
