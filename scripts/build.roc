app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Path

main! = |_args| {
	Path.create_all!("build")?
	common = [Path.utf8("scripts/build.roc"), ".tools/roc/roc", ".tools/roc/pins"]
	Cmd.call!(".tools/roc/roc", ["scripts/migration.roc", "generate"])?

	if stale!("build/sqlc-gen-roc", common.append("scripts/sqlc_gen_roc.roc"))? {
		Cmd.call!(".tools/roc/roc", ["build", "--output=build/sqlc-gen-roc", "scripts/sqlc_gen_roc.roc"])?
	}
	Cmd.call!(".tools/sqlc", ["generate"])?
	generated = Path.read_utf8!("build/Queries.roc")?
	formatted = Cmd.new(".tools/roc/roc").args(["fmt", "--stdin"]).stdin(Bytes(generated.to_utf8())).capture!()?
	if !Path.exists!("src/core/Queries.roc")? or Path.read_utf8!("src/core/Queries.roc")? != formatted {
		Path.write_utf8!("src/core/Queries.roc", formatted)?
	}

	Cmd.call!("zig", ["build", "--prefix", "build", "--cache-dir", "build/zig-cache"])
}

stale! = |output, inputs| {
	if !Path.exists!(output)? {
		return Ok(True)
	}
	modified = Path.time_modified!(output)?
	for input in inputs {
		if Path.time_modified!(input)? > modified {
			return Ok(True)
		}
	}
	Ok(False)
}
