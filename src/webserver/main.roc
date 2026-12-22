app [main!] { core: "../core/main.roc", pf: platform "../../platform/webserver/main.roc" }

import Config
import Events
import Sessions
import pf.Headers
import pf.HttpServer
import pf.Mailbox
import pf.Stderr
import pf.Task
import core.Core

decode_message : Str -> Try(Core.Submission, [InvalidMessage])
decode_message = |body| {
	parsed : Try({ message : Str, session_id ?: Str, client_message_id ?: Str }, _)
	parsed = Json.parse(body)
	request = parsed.map_err(|_| InvalidMessage)?
	to = match request.?session_id {
		Ok(id) => Some(id)
		Err(_) => None
	}
	client_message_id = match request.?client_message_id {
		Ok(id) => Some(Core.canonical_message_id(id).map_err(|_| InvalidMessage)?)
		Err(_) => None
	}
	Ok({ content: request.message, to, client_message_id })
}

expect decode_message("{\"message\":\"hello\"}") == Ok({ content: "hello", to: None, client_message_id: None })
expect decode_message("{\"message\":\"hello\",\"session_id\":\"abc\"}") == Ok({ content: "hello", to: Some("abc"), client_message_id: None })
expect decode_message("{\"message\":\"hello\",\"session_id\":42}") == Err(InvalidMessage)

expect {
	id = "01234567-89ab-cdef-0123-456789abcdef"
	decode_message("{\"message\":\"hello\",\"client_message_id\":\"${id}\"}") == Ok({ content: "hello", to: None, client_message_id: Some(id) }) and
		decode_message("{\"message\":\"hello\",\"session_id\":\"abc\",\"client_message_id\":\"01234567-89AB-cDeF-0123-456789ABCDEF\"}") == Ok({ content: "hello", to: Some("abc"), client_message_id: Some(id) })
}

expect {
	["null", "42", "false", "[]", "{}"].concat(
		[
			"",
			"0123456789abcdef0123456789abcdef",
			"01234567-89ab-cdef-0123-456789abcdeg",
			"01234567-89a-bcdef-0123-456789abcdef",
			" 01234567-89ab-cdef-0123-456789abcdef",
		].map(Json.to_str),
	).all(|id| decode_message("{\"message\":\"hello\",\"client_message_id\":${id}}") == Err(InvalidMessage))
}

authenticate : Str, Headers -> Try({}, HttpServer.Response)
authenticate = |token, headers| match headers.get_all("authorization") {
	[header] if header == "Bearer ${token}" => Ok({})
	[] | [_] => Err(HttpServer.plain(401, "Unauthorized"))
	_ => Err(HttpServer.plain(400, "Duplicate Authorization header"))
}

valid_bearer = { name: "Authorization", value: "Bearer local-token" }

expect authenticate("local-token", Headers.from_list([valid_bearer])) == Ok({})
expect authenticate("local-token", Headers.from_list([])) == Err(HttpServer.plain(401, "Unauthorized"))
expect authenticate("local-token", Headers.from_list([valid_bearer, { name: "authorization", value: "Bearer other" }])) == Err(HttpServer.plain(400, "Duplicate Authorization header"))

respond! = |storage, inbox, token, request| {
	match authenticate(token, request.headers) {
		Ok({}) => {}
		Err(response) => return response
	}
	method_not_allowed = HttpServer.plain(405, "Method not allowed")
	match request.path.drop_prefix("/").split_on("/") {
		[""] if request.path == "/" => method_not_allowed
		["events"] => match request.method {
			Get => Events.list!(storage, request.query)
			_ => method_not_allowed
		}
		["sessions"] => match request.method {
			Get => Sessions.list!(storage, request)
			_ => method_not_allowed
		}
		["sessions", id] if !id.is_empty() => match request.method {
			Patch => Sessions.rename!(storage, request, id)
			Delete => Sessions.delete!(inbox, id)
			_ => method_not_allowed
		}
		["message"] => match request.method {
			Post => message_response!(inbox, request)
			_ => method_not_allowed
		}
		_ => HttpServer.plain(404, "Not found")
	}
}

message_response! = |inbox, request| {
	submission = match decode_message(request.body) {
		Ok(value) => value
		Err(InvalidMessage) => return HttpServer.plain(400, "Expected a message string, optional session_id string and optional client_message_id UUID")
	}
	match Core.submit!(inbox, submission) {
		Ok({}) => HttpServer.text("")
		Err(Closed) => HttpServer.plain(503, "Application stopped")
		Err(Conflict) => HttpServer.plain(409, "client_message_id already used for a different submission")
		Err(UnknownSession) => HttpServer.plain(404, "Session not found")
		Err(EmptyInstruction) => HttpServer.plain(400, "Expected a nonempty instruction")
		Err(SubmissionFailed(detail)) => {
			Stderr.line!("Could not record submission: ${detail}")
			HttpServer.plain(500, "Could not record submission")
		}
	}
}

main! : List(Str) => I32
main! = |args| exit_status!(run!(args))

run! : List(Str) => Try({}, Str)
run! = |args| match args {
	[] => serve!()
	["rebuild"] => Core.rebuild!(Config.directory!()?)
	["migrate", "up"] => Core.migrate!(Config.directory!()?, Latest)
	["migrate", "down", "--to", version] => {
		target = match U64.from_str(version) {
			Ok(n) => n
			Err(_) => return Err("Expected a numeric migration version")
		}
		Core.migrate!(Config.directory!()?, DownTo(target))
	}
	_ => Err("Usage: birdcage-server [rebuild | migrate up | migrate down --to N]")
}

exit_status! : Try({}, Str) => I32
exit_status! = |result| match result {
	Ok({}) => 0
	Err(detail) => {
		Stderr.line!(detail)
		1
	}
}

serve! : () => Try({}, Str)
serve! = || {
	Config.{ listen: address, token, openai_api_key, sessions_directory } = Config.load!()?
	storage = Core.open_storage!(sessions_directory)?
	pending = Core.pending_sessions!(storage)?
	listener = HttpServer.bind!(address).map_err(|error| "Web server: ${Str.inspect(error)}")?
	inbox : Core.Inbox
	inbox = Mailbox.new!()
	match Task.run!(|| Core.run!(inbox, storage, openai_api_key, pending)) {
		Ok({}) => {}
		Err(error) => {
			listener.close!()
			inbox.close!()
			return Err("Could not start application: ${Str.inspect(error)}")
		}
	}
	Stderr.line!("Listening on http://${address}")
	result = listener.serve!(|request| respond!(storage, inbox, token, request))
	inbox.close!()
	result.map_err(|error| "HTTP server: ${Str.inspect(error)}")
}
