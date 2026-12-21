import pf.Env

Config := { listen : Str, token : Str, openai_api_key : Str, sessions_directory : Str }.{
	directory! = || resolve_directory(Env.var!("XDG_STATE_HOME"), Env.var!("HOME"))

	openai_key! = || configured_credential("OPENAI_API_KEY", setting!("OPENAI_API_KEY", "")?)

	load! : () => Try(Config, Str)
	load! = || {
		sessions_directory = directory!()?
		listen = setting!("BIRDCAGE_LISTEN", "127.0.0.1:3000")?
		openai_api_key = openai_key!()?
		token = configured_credential("BIRDCAGE_API_TOKEN", setting!("BIRDCAGE_API_TOKEN", "")?)?
		Ok(Config.{ listen, token, openai_api_key, sessions_directory })
	}
}

EnvValue : Try(Str, [NotFound, InvalidUnicode])

configured_credential : Str, Str -> Try(Str, Str)
configured_credential = |name, value| if value.is_empty() {
	Err("${name} is not configured")
} else {
	Ok(value)
}

setting! = |name, fallback| resolve_setting(name, Env.var!(name), fallback)

resolve_setting : Str, EnvValue, Str -> Try(Str, Str)
resolve_setting = |name, value, fallback| match value {
	Err(NotFound) => Ok(fallback)
	Err(InvalidUnicode) => Err("${name} must be valid UTF-8")
	Ok("") if !fallback.is_empty() => Err("${name} must not be empty")
	Ok(configured) => Ok(configured)
}

resolve_directory : EnvValue, EnvValue -> Try(Str, Str)
resolve_directory = |state, home| match state {
	Ok(path) if path.starts_with("/") => Ok("${path}/birdcage/sessions")
	_ => match home {
		Ok(path) if path.starts_with("/") => Ok("${path}/.local/state/birdcage/sessions")
		Ok(_) => Err("HOME is not an absolute path")
		Err(NotFound) => Err("No state directory: set XDG_STATE_HOME or HOME")
		Err(InvalidUnicode) => Err("HOME must be valid UTF-8")
	}
}

expect resolve_directory(Ok("/state"), Ok("/home/me")) == Ok("/state/birdcage/sessions")
expect resolve_directory(Ok("relative"), Ok("/home/me")) == Ok("/home/me/.local/state/birdcage/sessions")
expect resolve_directory(Err(NotFound), Ok("relative")).is_err()
expect resolve_directory(Err(NotFound), Err(NotFound)).is_err()
expect resolve_setting("LISTEN", Err(NotFound), "localhost") == Ok("localhost")
expect resolve_setting("LISTEN", Ok(""), "localhost").is_err()
expect configured_credential("KEY", "") == Err("KEY is not configured")
expect configured_credential("KEY", "abc") == Ok("abc")
expect resolve_setting("KEY", Err(InvalidUnicode), "").is_err()
