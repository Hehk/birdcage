app [main!] { core: "../core/main.roc", pf: platform "../../platform/main.roc" }

import pf.Env
import pf.Stderr
import pf.Stdout
import core.Core

parse_message_args : List(Str) -> Try({ message : Str, session : Core.SessionTarget }, [InvalidMessageArgs])
parse_message_args = |args| match args {
	["--session", id, message] => Ok({ message, session: Existing(id) })
	[message, "--session", id] => Ok({ message, session: Existing(id) })
	["--session"] => Err(InvalidMessageArgs)
	[message] => Ok({ message, session: New })
	_ => Err(InvalidMessageArgs)
}

expect parse_message_args(["--session", "id", "hello"]) == Ok({ message: "hello", session: Existing("id") })
expect parse_message_args(["hello", "--session", "id"]) == Ok({ message: "hello", session: Existing("id") })
expect parse_message_args(["hello", "--session"]) == Err(InvalidMessageArgs)

handle_message! : List(Str) => Try({}, Str)
handle_message! = |args| {
	parsed = parse_message_args(args).map_err(|InvalidMessageArgs| "Invalid message")?
	key = Env.var!("OPENAI_API_KEY").map_err(
		|error| match error {
			NotFound => "OPENAI_API_KEY not found"
			InvalidUnicode => "OPENAI_API_KEY contains invalid unicode"
		},
	)?
	if key.is_empty() {
		return Err("OPENAI_API_KEY is empty")
	}
	storage = Core.open_storage!()?
	result = Core.message!(storage, key, parsed.session, parsed.message, |_reply| {})
	closed = Core.close_storage!(storage)
	{ id, answer } = result?
	closed?
	Stdout.line!(answer)
	Stdout.line!("session_id: ${id}")
	Ok({})
}

handle_help! = || {
	Stdout.line!("Usage: birdcage message [--session <id>] <text>\n       birdcage message <text> --session <id>")
	0
}

main! = |args| {
	match args {
		["message", .. as rest] => match handle_message!(rest) {
			Ok({}) => 0
			Err(detail) => {
				Stderr.line!(detail)
				1
			}
		}
		["help"] => handle_help!()
		_ => {
			Stderr.line!("Invalid usage, run `birdcage help` for help")
			1
		}
	}
}
