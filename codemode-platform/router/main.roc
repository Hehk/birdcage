platform "router-agent"
	requires {
		main! : {} => Try(Str, Str)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted {
		"bc_correct_session": Tools.correct_session!,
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
run! = main!
