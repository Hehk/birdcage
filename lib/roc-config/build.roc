app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd
import pf.Env
import pf.OsStr
import pf.Path

main! = |args| match args {
	[input, output] => Env.with_temp_dir!(|dir| build!(input, output, dir))
	_ => Err(Usage("build.roc APP OUTPUT"))
}

build! = |input, output, dir| {
	source = dirname(Env.program_name!()?.to_str_try()?)
	build = Path.to_str(dir)?
	compiler = compiler!()?
	roc = OsStr.from_str(compiler)
	glue = OsStr.from_str(setting!("ROC_ZIG_GLUE", "${dirname(compiler)}/ZigGlue.roc"))
	cc = OsStr.from_str(setting!("CC", "cc"))

	Cmd.call!(roc, ["glue", glue, dir.to_os_str(), "${source}/main.roc"])?
	Cmd.call!(roc, ["build", "--opt=dev", "--target=x64glibc", "--output=${build}/app.a", input])?
	Cmd.call!("zig", ["build-obj", "-lc", "-O", "ReleaseSmall", "-fcompiler-rt", "--dep", "abi", "-Mroot=${source}/host.zig", "-Mabi=${build}/roc_platform_abi.zig", "-femit-bin=${build}/host.o"])?
	Path.create_all!(Path.utf8(dirname(output.to_str_try()?)))?
	Cmd.call!(cc, ["${build}/host.o", "${build}/app.a", "-no-pie", "-Wl,-z,noexecstack", "-lm", "-o", output])
}

dirname : Str -> Str
dirname = |path| match path.split_last("/") {
	Ok({ before: "", .. }) => "/"
	Ok({ before, .. }) => before
	Err(_) => "."
}

setting! = |name, fallback| match Env.var_str!(name) {
	Ok(value) if !value.is_empty() => value
	_ => fallback
}

compiler! = || {
	roc = setting!("ROC", "roc")
	if roc.contains("/") {
		return Ok(roc)
	}
	for dir in Env.var_str!("PATH")?.split_on(":") {
		candidate = if (dir.is_empty()) "./${roc}" else "${dir}/${roc}"
		if Cmd.check_available!(candidate) {
			return Ok(candidate)
		}
	}
	Err(CompilerNotFound(roc))
}
