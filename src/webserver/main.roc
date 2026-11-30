app [main!] { core: "../core/main.roc", pf: platform "../../platform/main.roc" }

import pf.HttpServer
import pf.Stderr
import core.Core

main! : List(Str) => I32
main! = |_args| {
	storage = match Core.open_storage!() {
		Ok(value) => value
		Err(detail) => {
			Stderr.line!(detail)
			return 1
		}
	}
	address = "127.0.0.1:3000"
	server = HttpServer.create()
		.get("/", |_path| HttpServer.text("Hello, world!"))
		.get(
			"/sessions",
			|_path| match Core.list_sessions!(storage) {
				Ok(ids) => HttpServer.text(Json.to_str({ sessions: ids }))
				Err(detail) => {
					Stderr.line!("Could not list sessions: ${detail}")
					{ status: 500, body: "Could not list sessions" }
				}
			},
		)
	match server.serve!(address) {
		Ok({}) => {
			Stderr.line!("Listening on http://${address}")
			0
		}
		Err(detail) => {
			_ = Core.close_storage!(storage)
			Stderr.line!("Web server: ${detail}")
			1
		}
	}
}
