platform "worker-agent"
	requires {
		main! : {} => Try(Str, _)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted {
		"bc_bash": Wire.bash!,
		"bc_edit": Wire.edit!,
		"bc_read": Wire.read!,
		"bc_send_summary": Wire.send_summary!,
		"bc_write": Wire.write!,
	}
	targets: {
		wasm32: {
			inputs: [app],
			output: Archive,
		},
	}

import Tools
import Wire

run! : {} => Try(Str, Str)
run! = |input| main!(input).map_err(Str.inspect)
