platform "codemode-platform"
	requires {
		main! : {} => Try(Str, Str)
	}
	exposes [Tools]
	packages {}
	provides { "roc_script": run! }
	hosted { "bc_call": Request.call!, "bc_read": Tools.read! }
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Tools
import Request

run! : {} => Try(Str, Str)
run! = main!
