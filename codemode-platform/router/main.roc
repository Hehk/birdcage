platform "router-agent"
	requires {
		main! : {} => Try(Str, _)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted {
		"bc_create_session": Tools.create_session!,
		"bc_send_to_session": Tools.send_to_session!,
		"bc_sessions_list": Tools.sessions_list!,
		"bc_sessions_read": Tools.sessions_read!,
		"bc_sessions_search": Tools.sessions_search!,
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
