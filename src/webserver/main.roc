app [main!] { pf: platform "../../platform/main.roc" }

import pf.HttpServer
import pf.Stderr

main! : List(Str) => I32
main! = |_args| {
	address = "127.0.0.1:3000"
	server = HttpServer.create().get("/", |_path| HttpServer.text("Hello, world!"))
	match server.serve!(address) {
		Ok({}) => {
			Stderr.line!("Listening on http://${address}")
			0
		}
		Err(detail) => {
			Stderr.line!("Web server: ${detail}")
			1
		}
	}
}
