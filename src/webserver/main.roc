app [main!] { core: "../core/main.roc", pf: platform "../../platform/main.roc" }

import Config
import pf.HttpServer
import pf.Stderr
import pf.Task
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

authorized : Str, Str -> Bool
authorized = |token, header| header == "Bearer ${token}"

expect authorized("local-token", "Bearer local-token")
expect !authorized("local-token", "")

message_response! = |storage, configured_token, openai_api_key, request| {
	token = match configured_token {
		Ok(value) => value
		Err(detail) => return HttpServer.plain(503, detail)
	}
	if !authorized(token, request.authorization) {
		return HttpServer.plain(401, "Unauthorized")
	}
	parsed = match decode_message(request.body) {
		Ok(value) => value
		Err(InvalidMessage) => return HttpServer.plain(400, "Expected a JSON object with a message string and optional session_id string")
	}
	result = Task.after!(
		|| match parsed.session {
			Route => Core.submit_message!(storage, parsed.message).map_err(|detail| SubmitFailed(detail))
			Existing(id) => Core.submit_session_message!(storage, id, parsed.message)
		},
		|id| process!(storage, openai_api_key, id),
	)
	match result {
		Ok(event_id) => HttpServer.plain(202, Json.to_str({ chat_event_id: event_id }))
		Err(Rejected(_)) => HttpServer.plain(503, "Background queue unavailable")
		Err(PrepareFailed(UnknownSession)) => HttpServer.plain(404, "Session not found")
		Err(PrepareFailed(SubmitFailed(detail))) => {
			Stderr.line!("Message failed: ${detail}")
			HttpServer.plain(500, "Message failed")
		}
	}
}

chat_response! = |storage| match Core.list_chat!(storage) {
	Ok(events) => HttpServer.json(Json.to_str({ events: events }))
	Err(detail) => {
		Stderr.line!("Could not list chat: ${detail}")
		HttpServer.plain(500, "Could not list chat")
	}
}

process! = |storage, openai_api_key, id| match Core.process_message!(storage, openai_api_key, id) {
	Ok({}) => {}
	Err(detail) => Stderr.line!("Message ${id}: ${detail}")
}

startup_recovery! = |storage| {
	Core.fail_interrupted_turns!(storage)?
	Core.recoverable_sources!(storage)
}

main! : List(Str) => I32
main! = |_args| {
	Config.{ listen: address, token, openai_api_key, sessions_directory } = match Config.load!() {
		Ok(value) => value
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	storage = match Core.open_storage!(sessions_directory) {
		Ok(value) => value
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	pending = match startup_recovery!(storage) {
		Ok(ids) => ids
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}

	server = HttpServer.create()
		.get("/", |_path| HttpServer.text("Hello, world!"))
		.get(
			"/sessions",
			|_path| match Core.list_sessions!(storage) {
				Ok(ids) => HttpServer.text(Json.to_str({ sessions: ids }))
				Err(detail) => {
					Stderr.line!("Could not list sessions: ${detail}")
					HttpServer.plain(500, "Could not list sessions")
				}
			},
		)
		.get("/chat", |_request| chat_response!(storage))
		.post("/message", |request| message_response!(storage, token, openai_api_key, request))
	match server.serve!(address) {
		Ok({}) => {
			Stderr.line!("Listening on http://${address}")
			if !pending.is_empty() {
				match Task.run!(
					|| for id in pending {
						process!(storage, openai_api_key, id)
					},
				) {
					Ok({}) => {}
					Err(detail) => Stderr.line!("Could not schedule startup recovery: ${detail}")
				}
			}
			0
		}
		Err(detail) => {
			Stderr.line!("Web server: ${detail}")
			1
		}
	}
}
