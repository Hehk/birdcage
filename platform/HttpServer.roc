import HttpListener

HttpServer := { routes : List({ method : Str, path : Str, handler : (HttpListener.Request => HttpListener.Response) }) }.{
	Request : HttpListener.Request
	Response : HttpListener.Response
	Handler : Request => Response

	create : () -> HttpServer
	create = || { routes: [] }

	get : HttpServer, Str, Handler -> HttpServer
	get = |server, path, handler| register(server, "GET", path, handler)

	post : HttpServer, Str, Handler -> HttpServer
	post = |server, path, handler| register(server, "POST", path, handler)

	text : Str -> Response
	text = |body| plain(200, body)

	plain : U16, Str -> Response
	plain = |status, body| { status, body, content_type: "text/plain; charset=utf-8" }

	json : Str -> Response
	json = |body| { status: 200, body, content_type: "application/json" }

	serve! : HttpServer, Str => Try({}, Str)
	serve! = |server, address| HttpListener.listen!(address, Box.box(|request| dispatch!(server, request)))

	dispatch! : HttpServer, Request => Response
	dispatch! = |{ routes }, request| {
		var $path_exists = False
		for route in routes {
			if route.path == request.path {
				$path_exists = True
				if route.method == request.method {
					handler! = route.handler
					return handler!(request)
				}
			}
		}
		if $path_exists {
			plain(405, "Method not allowed")
		} else {
			plain(404, "Not found")
		}
	}

	register : HttpServer, Str, Str, Handler -> HttpServer
	register = |{ routes }, method, path, handler| { routes: routes.append({ method, path, handler }) }
}
