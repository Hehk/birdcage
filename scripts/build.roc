app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Path
import pf.Stdout

main! = |args| {
	Path.create_all!("build")?
	common = [Path.utf8("scripts/build.roc"), ".tools/roc/roc", ".tools/roc/pins"]
	match args {
		[] => server!(common)
		[arg] if arg == "config" => config_host!(common)
		_ => Err(Usage("build.roc [config]"))
	}
}

config_host! = |common| {
	source = "lib/roc-config"
	target = "${source}/targets/x64musl"
	host = "${target}/host.o"
	modules = Path.list!(Path.utf8(source))?.keep_if(|path| path.display().ends_with(".roc"))
	inputs = common.concat(modules).concat([".tools/roc/ZigGlue.roc", Path.utf8("${source}/host.zig")])
	if !stale!(Path.utf8(host), inputs)? {
		return Ok({})
	}

	Path.create_all!(Path.utf8(target))?
	Cmd.call!(".tools/roc/roc", ["glue", ".tools/roc/ZigGlue.roc", "build/config-glue", "${source}/main.roc"])?
	Cmd.call!(
		"zig",
		[
			"build-obj",
			"-target",
			"x86_64-linux-musl",
			"-O",
			"ReleaseSmall",
			"-fcompiler-rt",
			"--dep",
			"abi",
			"-Mroot=${source}/host.zig",
			"-Mabi=build/config-glue/roc_platform_abi.zig",
			"-femit-bin=${host}",
		],
	)
}

server! = |common| {
	webserver_platform = sources!("platform/webserver")?

	if stale!("build/roc_platform_abi.zig", common.concat(webserver_platform).append(".tools/roc/ZigGlue.roc"))? {
		Stdout.line!("Generating Zig bindings")?
		Cmd.call!(".tools/roc/roc", ["glue", ".tools/roc/ZigGlue.roc", "build/glue", "platform/webserver/main.roc"])?
		Path.rename!("build/glue/roc_platform_abi.zig", "build/roc_platform_abi.zig")?
	}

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
