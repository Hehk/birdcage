app [main!] { pf: platform "../platform/main.roc" }

import pf.Stdout
import pf.Task

main! = |_args| {
	Task.run!(
		|| {
			Task.run!(|| Stdout.line!("peer"))
			Task.sleep!(50)
			Stdout.line!("awake")
		},
	)
	0
}
