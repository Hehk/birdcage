platform "codemode-platform"
	requires {
		main! : {} => Try(Str, Str)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted {
		"bc_bash": Tools.bash!,
		"bc_edit": Tools.edit!,
		"bc_read": Tools.read!,
		"bc_write": Tools.write!,
	}
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Tools

run! : {} => Try(Str, Str)
run! = main!
