platform "router-agent"
	requires {
		main! : {} => Try(Str, _)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted {
		"bc_create_session": Wire.create_session!,
		"bc_send_to_session": Wire.send_to_session!,
		"bc_sessions_list": Wire.sessions_list!,
		"bc_sessions_read": Wire.sessions_read!,
		"bc_sessions_search": Wire.sessions_search!,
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
