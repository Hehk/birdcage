platform "codemode-platform"
	requires {
		main! : {} => Try(Str, Str)
	}
	exposes [Workspace]
	packages {}
	provides { "roc_script": run! }
	hosted { "bc_call": Request.call!, "bc_read": Workspace.read! }
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Workspace
import Request

run! : {} => Try(Str, Str)
run! = main!
