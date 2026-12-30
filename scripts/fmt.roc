app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd

main! = |args| {
	check = if args.contains("--check") {
		["--check"]
	} else {
		[]
	}
	roc = [".tools/roc/roc", "fmt"].concat(check)
	Cmd.call!("fd", ["--type", "f", "--case-sensitive", "--no-require-git", "--glob", "*.roc", "-X"].concat(roc))?
	Cmd.call!("zig", ["fmt"].concat(check).concat(["platform", "lib/roc-config"]))
}
