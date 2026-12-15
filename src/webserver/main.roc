app [main!] { core: "../core/main.roc", pf: platform "../../platform/webserver/main.roc" }

import Config
import Sessions
import pf.Headers
import pf.HttpServer
import pf.Stderr
import core.Core

decode_message : Str -> Try({ message : Str, session : [Route, Existing(Str)] }, [InvalidMessage])
decode_message = |body| {
	parsed : Try({ message : Str, session_id ?: Str }, _)
	parsed = Json.parse(body)
	request = parsed.map_err(|_| InvalidMessage)?
	session = match request.?session_id {
		Ok(id) => Existing(id)
		Err(_) => Route
	}
	Ok({ message: request.message, session })
}

expect decode_message("{\"message\":\"hello\"}") == Ok({ message: "hello", session: Route })
expect decode_message("{\"message\":\"hello\",\"session_id\":\"abc\"}") == Ok({ message: "hello", session: Existing("abc") })
expect decode_message("{\"message\":\"hello\",\"session_id\":42}") == Err(InvalidMessage)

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

respond! = |storage, token, request| {
	match authenticate(token, request.headers) {
		Ok({}) => {}
		Err(response) => return response
	}
	method_not_allowed = HttpServer.plain(405, "Method not allowed")
	match request.path.drop_prefix("/").split_on("/") {
		[""] if request.path == "/" => method_not_allowed
		["sessions"] => match request.method {
			Get => Sessions.list!(storage, request)
			_ => method_not_allowed
		}
		["sessions", id] if !id.is_empty() => match request.method {
			Get => Sessions.detail!(storage, request, id)
			Patch => Sessions.rename!(storage, request, id)
			Delete => Sessions.delete!(storage, id)
			_ => method_not_allowed
		}
		["message"] => match request.method {
			Post => message_response!(request)
			_ => method_not_allowed
		}
		_ => HttpServer.plain(404, "Not found")
	}
}

message_response! = |request| {
	parsed = match decode_message(request.body) {
		Ok(value) => value
		Err(InvalidMessage) => return HttpServer.plain(400, "Expected a JSON object with a message string and optional session_id string")
	}
	submission = match parsed.session {
		Route => Route(parsed.message)
		Existing(id) => Direct({ to: id, content: parsed.message })
	}
	match Core.submit!(submission) {
		Ok(event_id) => HttpServer.plain(202, Json.to_str({ chat_event_id: event_id }))
		Err(Busy) => HttpServer.plain(503, "Background queue unavailable")
		Err(UnknownSession) => HttpServer.plain(404, "Session not found")
		Err(SubmitFailed(detail)) => {
			Stderr.line!("Message failed: ${detail}")
			HttpServer.plain(500, "Message failed")
		}
	}
}

main! : List(Str) => I32
main! = |args| match args {
	[] => serve!()
	["migrate", "up"] => migrate!(Latest)
	["migrate", "down", "--to", version] => {
		target = match U64.from_str(version) {
			Ok(n) => n
			Err(_) => {
				Stderr.line!("Expected a numeric migration version")
				return 1
			}
		}
		migrate!(DownTo(target))
	}
	_ => {
		Stderr.line!("Usage: birdcage-server [migrate up | migrate down --to N]")
		1
	}
}

migrate! = |target| {
	result = match Config.directory!() {
		Ok(directory) => Core.migrate!(directory, target)
		Err(detail) => Err(detail)
	}
	match result {
		Ok({}) => 0
		Err(detail) => {
			Stderr.line!(detail)
			1
		}
	}
}

serve! = || {
	Config.{ listen: address, token, openai_api_key, sessions_directory } = match Config.load!() {
		Ok(value) => value
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	storage = match Core.open_storage!(sessions_directory, Latest) {
		Ok(value) => value
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	pending = match Core.pending_sessions!(storage) {
		Ok(ids) => ids
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}

	match HttpServer.listen!(address, |request| respond!(storage, token, request)) {
		Ok({}) => {
			Stderr.line!("Listening on http://${address}")
			Core.run!(storage, openai_api_key, pending)
			0
		}
		Err(detail) => {
			Stderr.line!("Web server: ${Str.inspect(detail)}")
			1
		}
	}
}
