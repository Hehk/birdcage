app [main!] { core: "../core/main.roc", pf: platform "../../platform/main.roc" }

import pf.Env
import pf.Stderr
import pf.Stdout
import core.Core

parse_message_args : List(Str) -> Try({ message : Str, session : [Route, Existing(Str)] }, [InvalidMessageArgs])
parse_message_args = |args| match args {
	# TODO this parser is cursed because it scales with the permutations of options...
	["--session", id, message] => Ok({ message, session: Existing(id) })
	[message, "--session", id] => Ok({ message, session: Existing(id) })
	["--session"] => Err(InvalidMessageArgs)
	[message] => Ok({ message, session: Route })
	_ => Err(InvalidMessageArgs)
}

expect parse_message_args(["--session", "id", "hello"]) == Ok({ message: "hello", session: Existing("id") })
expect parse_message_args(["hello", "--session", "id"]) == Ok({ message: "hello", session: Existing("id") })
expect parse_message_args(["hello", "--session"]) == Err(InvalidMessageArgs)

handle_message! : List(Str) => Try({}, Str)
handle_message! = |args| {
	parsed = parse_message_args(args).map_err(|InvalidMessageArgs| "Invalid message")?
	storage = Core.open_storage!()?
	result = match parsed.session {
		Route => match Core.submit_message!(storage, parsed.message) {
			Ok(id) => Ok("chat_event_id: ${id}")
			Err(error) => Err(error)
		}
		Existing(id) => message_session!(storage, id, parsed.message)
	}
	closed = Core.close_storage!(storage)
	reply = result?
	closed?
	Stdout.line!(reply)
	Ok({})
}

message_session! = |storage, id, message| {
	key = Env.var!("OPENAI_API_KEY").map_err(
		|error| match error {
			NotFound => "OPENAI_API_KEY not found"
			InvalidUnicode => "OPENAI_API_KEY contains invalid unicode"
		},
	)?
	if key.is_empty() {
		return Err("OPENAI_API_KEY is empty")
	}
	{ answer, id: session_id } = Core.message_session!(storage, key, id, message, |_reply| {})?
	Ok("${answer}\nsession_id: ${session_id}")
}

handle_help! = || {
	Stdout.line!("Usage: birdcage message [--session <id>] <text>\n       birdcage message <text> --session <id>\nWithout --session, message saves the request and returns its chat event ID.")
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
