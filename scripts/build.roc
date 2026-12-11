app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Path
import pf.Stdout

main! = |_args| {
	Path.create_all!("build")?
	common = [Path.utf8("scripts/build.roc"), ".tools/roc/roc", ".tools/roc/pins"]
	platform_sources = sources!("platform")?

	if stale!("build/roc_platform_abi.zig", common.concat(platform_sources).append(".tools/roc/ZigGlue.roc"))? {
		Stdout.line!("Generating Zig bindings")?
		Cmd.call!(".tools/roc/roc", ["glue", ".tools/roc/ZigGlue.roc", "build/glue", "platform/main.roc"])?
		Path.rename!("build/glue/roc_platform_abi.zig", "build/roc_platform_abi.zig")?
	}

	worker_tools = Path.read_utf8!("codemode-platform/worker/Tools.roc")?
	worker_literal = Json.to_str(worker_tools).replace_each("$", "\\$")
	router_tools = Path.read_utf8!("codemode-platform/router/Tools.roc")?
	router_literal = Json.to_str(router_tools).replace_each("$", "\\$")
	module_source = "# Generated from codemode-platform by scripts/build.roc.\nCodemodeToolsGen := [].{\n\tworker : Str\n\tworker = ${worker_literal}\n\trouter : Str\n\trouter = ${router_literal}\n}\n"
	generated = Path.utf8("src/core/CodemodeToolsGen.roc")
	if !Path.exists!(generated)? or Path.read_utf8!(generated)? != module_source {
		Path.write_utf8!(generated, module_source)?
	}

	inputs = common.concat(platform_sources).concat(sources!("src")?)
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
			} else if name.ends_with(".roc") {
				$sources = $sources.append(path)
			}
		}
	}
	Ok($sources)
}
