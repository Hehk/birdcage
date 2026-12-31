platform "RouterRepl"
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
			inputs: ["host.wasm", app],
			exports: ["run"],
			maximum_memory: 4194304,
			initial_stack_size: 65536,
		},
	}

import Tools

run! : {} => Try(Str, Str)
run! = |input| main!(input).map_err(Str.inspect)
