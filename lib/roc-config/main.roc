platform "roc-config"
	requires {
		main : Config
	}
	exposes [Config, Yaml]
	packages {}
	provides { "roc_main": render }
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Config
import Yaml

render : {} -> { files : List({ path : Str, content : Str }), issues : List({ message : Str, fatal : Bool }) }
render = |_| {
	files: main.contents().to_list().map(|(path, content)| { path, content }),
	issues: main.issues().map(
		|issue| match issue {
			Error(message) => { message, fatal: True }
			Warning(message) => { message, fatal: False }
		},
	),
}
