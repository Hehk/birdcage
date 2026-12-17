platform "roc-config"
	requires {
		main : Config
	}
	exposes [Config, Value, Yaml]
	packages {}
	provides { "roc_main": render }
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Config
import Value
import Yaml

render : {} -> { files : List({ path : Str, content : Str }), issues : List(Config.Issue) }
render = |_| {
	files: main.contents().to_list().map(|(path, content)| { path, content }),
	issues: main.issues(),
}
