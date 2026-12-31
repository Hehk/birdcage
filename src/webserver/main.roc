app [main!] { core: "../core/main.roc", http: "../sync-http/main.roc", pf: platform "../../platform/webserver/main.roc", uuid: "../../lib/uuid/main.roc" }

import Config
import Events
import Messages
import Sessions
import pf.Headers
import pf.HttpServer
import pf.Mailbox
import pf.Stderr
import pf.Task
import core.Core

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
			Post => Messages.submit!(inbox, request)
			_ => method_not_allowed
		}
		_ => HttpServer.plain(404, "Not found")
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
	opened = Core.open_storage!(sessions_directory)?
	inbox : Core.Inbox
	inbox = Mailbox.new!()
	storage = Core.with_wake(opened, inbox)
	(listener, finished) = match start!(storage, inbox, address, openai_api_key) {
		Ok(started) => started
		Err(detail) => {
			inbox.close!()
			_ = Core.close_storage!(storage)
			return Err(detail)
		}
	}
	Stderr.line!("Listening on http://${address}")
	result = listener.serve!(|request| respond!(storage, inbox, token, request))
	# Close rejects new sends; priority wakes still run between accepted commands.
	inbox.close!()
	app_result = finished.receive!() ?? Err("Application stopped without reporting its status")
	finished.close!()
	app_result.map_err(|detail| "Application stopped: ${detail}")?
	result.map_err(|error| "HTTP server: ${Str.inspect(error)}")
}

start! = |storage, inbox, address, key| {
	initial = Core.boot!(storage).map_err(|detail| "Could not replay application history: ${detail}")?
	listener = HttpServer.bind!(address).map_err(|error| "Web server: ${Str.inspect(error)}")?
	finished = Mailbox.new!()
	match Task.run!(
		|| {
			result = Core.run!(inbox, storage, key, initial)
			_ = finished.send!(result)
			if !result.is_ok() {
				listener.close!()
			}
			{}
		},
	) {
		Ok({}) => Ok((listener, finished))
		Err(error) => {
			listener.close!()
			finished.close!()
			Err("Could not start application: ${Str.inspect(error)}")
		}
	}
}
