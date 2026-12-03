app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd

main! = |_args| {
	Cmd.call!(".tools/roc/roc", ["test", "src/core/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/cli/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/webserver/main.roc"])?
	Cmd.call!("bash", ["scripts/test-host.sh"])?
	Ok({})
}
