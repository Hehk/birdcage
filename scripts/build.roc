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

	tools = Path.read_utf8!("codemode-platform/Tools.roc")?
	literal = Json.to_str(tools).replace_each("$", "\\$")
	module_source = "# Generated from codemode-platform/Tools.roc by scripts/build.roc.\nCodemodeToolsGen := [].{\n\ttool : Str\n\ttool = ${literal}\n}\n"
	generated = Path.utf8("src/core/CodemodeToolsGen.roc")
	if !Path.exists!(generated)? or Path.read_utf8!(generated)? != module_source {
		Path.write_utf8!(generated, module_source)?
	}

	guest = sources!("codemode-platform")?
	guest_glue = "build/codemode/roc_platform_abi.zig"
	Path.create_all!("build/codemode")?
	if stale!(guest_glue, common.concat(guest).append(".tools/roc/ZigGlue.roc"))? {
		Cmd.call!(".tools/roc/roc", ["glue", ".tools/roc/ZigGlue.roc", "build/codemode", "codemode-platform/main.roc"])?
	}
	if stale!("build/codemode/host.o", common.concat([guest_glue, "codemode-platform/host.zig", "codemode-platform/protocol.zig"]))? {
		Cmd.call!("zig", ["build-obj", "-target", "x86_64-linux-musl", "-fsingle-threaded", "-O", "ReleaseSmall", "-fcompiler-rt", "--dep", "abi", "-Mroot=codemode-platform/host.zig", "-Mabi=build/codemode/roc_platform_abi.zig", "-femit-bin=build/codemode/host.o"])?
	}
	if stale!("build/codemode/compile", common.append("codemode-platform/compile.zig"))? {
		Cmd.call!("zig", ["build-exe", "-static", "-target", "x86_64-linux-musl", "-O", "ReleaseSmall", "codemode-platform/compile.zig", "-femit-bin=build/codemode/compile"])?
	}

	if stale!("build/codemode/launch", common.append("platform/codemode/launch.zig"))? {
		Cmd.call!("zig", ["build-exe", "-static", "-target", "x86_64-linux-musl", "-lc", "-O", "ReleaseSmall", "platform/codemode/launch.zig", "-femit-bin=build/codemode/launch"])?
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
