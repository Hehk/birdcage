app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Path

main! = |_args| {
	generated = Path.read_utf8!("build/Queries.roc")?
	formatted = Cmd.new(".tools/roc/roc").args(["fmt", "--stdin"]).stdin(Bytes(generated.to_utf8())).capture!()?
	if !Path.exists!("src/core/Queries.roc")? or Path.read_utf8!("src/core/Queries.roc")? != formatted {
		Path.write_utf8!("src/core/Queries.roc", formatted)?
	}

	Ok({})
}
