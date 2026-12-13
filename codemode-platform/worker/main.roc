platform "worker-agent"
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
			inputs: [app],
			output: Archive,
		},
	}

import Tools

run! : {} => Try(Str, Str)
run! = |input| main!(input).map_err(Str.inspect)
