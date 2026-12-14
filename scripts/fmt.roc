app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Path

main! = |args| {
	check = args.keep_if(|arg| arg == "--check")
	Cmd.call!(".tools/roc/roc", ["fmt"].concat(check).concat(["src", "platform", "scripts", "config", "lib/roc-config"]))?
	Cmd.call!("zig", ["fmt"].concat(check).concat(["platform", "lib/roc-config"]))?

	# roc fmt skips extensionless files, even when named explicitly.
	path = Path.utf8("lib/roc-config/build")
	source = Path.read_bytes!(path)?
	formatted = Cmd.new(".tools/roc/roc").args(["fmt", "--stdin"]).stdin(Bytes(source)).run!()?.require_success()?.stdout_bytes
	if source == formatted {
		Ok({})
	} else if !check.is_empty() {
		Err(NeedsFormatting(path))
	} else {
		Path.write_bytes!(path, formatted)
	}
}
