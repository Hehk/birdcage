app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Path
import pf.Stdout

main! = |_args| {
	Path.create_all!("build")?
	common = [Path.utf8("scripts/build.roc"), ".tools/roc/roc", ".tools/roc/pins"]
	webserver_platform = sources!("platform/webserver")?

	if stale!("build/roc_platform_abi.zig", common.concat(webserver_platform).append(".tools/roc/ZigGlue.roc"))? {
		Stdout.line!("Generating Zig bindings")?
		Cmd.call!(".tools/roc/roc", ["glue", ".tools/roc/ZigGlue.roc", "build/glue", "platform/webserver/main.roc"])?
		Path.rename!("build/glue/roc_platform_abi.zig", "build/roc_platform_abi.zig")?
	}

	Cmd.call!(".tools/roc/roc", ["scripts/migration.roc", "generate"])?
	inputs = common.concat(webserver_platform).concat(sources!("platform/repl")?).concat(sources!("src")?).concat(sources!("migrations")?)
	if stale!("build/libserver.a", inputs)? {
		Stdout.line!("Compiling webserver")?
		Cmd.call!(".tools/roc/roc", ["build", "--opt=dev", "--target=x64glibc", "--output=build/libserver.next.a", "src/webserver/main.roc"])?
		Path.rename!("build/libserver.next.a", "build/libserver.a")?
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

sources! = |directory| {
	var $sources = [directory]
	for path in Path.list!(directory)? {
		name = Path.filename(path)?.display()
		if !name.starts_with(".") {
			if Path.is_dir!(path)? {
				$sources = $sources.concat(sources!(path)?)
			} else if name.ends_with(".roc") or name.ends_with(".sql") {
				$sources = $sources.append(path)
			}
		}
	}
	Ok($sources)
}
