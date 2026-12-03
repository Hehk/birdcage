app [main!] { core: "../core/main.roc", pf: platform "../../platform/main.roc" }

import pf.Env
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

authorize : Str, Str -> Try({}, [TokenNotConfigured, Unauthorized])
authorize = |token, header| {
	if token.is_empty() {
		Err(TokenNotConfigured)
	} else if header == "Bearer ${token}" {
		Ok({})
	} else {
		Err(Unauthorized)
	}
}

expect authorize("local-token", "Bearer local-token") == Ok({})
expect authorize("local-token", "") == Err(Unauthorized)
expect authorize("", "Bearer ") == Err(TokenNotConfigured)

message_response! = |storage, token, key, request| {
	match authorize(token, request.authorization) {
		Ok({}) => {}
		Err(TokenNotConfigured) => return { status: 503, body: "BIRDCAGE_API_TOKEN is not configured" }
		Err(Unauthorized) => return { status: 401, body: "Unauthorized" }
	}
	parsed = match decode_message(request.body) {
		Ok(value) => value
		Err(InvalidMessage) => return { status: 400, body: "Expected a JSON object with a message string and optional session_id string" }
	}
	if key.is_empty() {
		return { status: 503, body: "OPENAI_API_KEY is not configured" }
	}
	result = Task.after!(
		|| match parsed.session {
			Route => Core.submit_message!(storage, parsed.message).map_err(|detail| SubmitFailed(detail))
			Existing(id) => Core.submit_session_message!(storage, id, parsed.message)
		},
		|id| process!(key, id),
	)
	match result {
		Ok(event_id) => { status: 202, body: Json.to_str({ chat_event_id: event_id }) }
		Err(Rejected(_)) => { status: 503, body: "Background queue unavailable" }
		Err(PrepareFailed(UnknownSession)) => { status: 404, body: "Session not found" }
		Err(PrepareFailed(SubmitFailed(detail))) => {
			Stderr.line!("Message failed: ${detail}")
			{ status: 500, body: "Message failed" }
		}
	}
}

process! = |key, id| {
	match Core.with_storage!(|storage| Core.process_message!(storage, key, id)) {
		Ok(Ok({})) => {}
		Ok(Err(detail)) => Stderr.line!("Message ${id}: ${detail}")
		Err(detail) => Stderr.line!("Message ${id}: ${detail}")
	}
}

with_db! = |action!| match Core.with_storage!(action!) {
	Ok(response) => response
	Err(detail) => {
		Stderr.line!(detail)
		{ status: 500, body: "Database unavailable" }
	}
}

main! : List(Str) => I32
main! = |_args| {
	storage = match Core.open_storage!() {
		Ok(value) => value
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	key = Env.var!("OPENAI_API_KEY") ?? ""
	recover = if key.is_empty() {
		Ok([])
	} else {
		Core.recoverable_sources!(storage)
	}
	match Core.close_storage!(storage) {
		Ok({}) => {}
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	pending = match recover {
		Ok(ids) => ids
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	token = Env.var!("BIRDCAGE_API_TOKEN") ?? ""
	address = Env.var!("BIRDCAGE_LISTEN") ?? "127.0.0.1:3000"
	server = HttpServer.create()
		.get("/", |_path| HttpServer.text("Hello, world!"))
		.get(
			"/sessions",
			|_path| with_db!(
				|db| match Core.list_sessions!(db) {
					Ok(ids) => HttpServer.text(Json.to_str({ sessions: ids }))
					Err(detail) => {
						Stderr.line!("Could not list sessions: ${detail}")
						{ status: 500, body: "Could not list sessions" }
					}
				},
			),
		)
		.post("/message", |request| with_db!(|db| message_response!(db, token, key, request)))
	match server.serve!(address) {
		Ok({}) => {
			Stderr.line!("Listening on http://${address}")
			if !pending.is_empty() {
				Task.run!(
					|| for id in pending {
						process!(key, id)
					},
				)
			}
			0
		}
		Err(detail) => {
			Stderr.line!("Web server: ${detail}")
			1
		}
	}
}
