import HttpListener

HttpServer := { routes : List({ path : Str, handler : (Str => { status : U16, body : Str }) }) }.{
	Request : Str
	Response : { status : U16, body : Str }
	Handler : Request => Response

	create : () -> HttpServer
	create = || { routes: [] }

	get : HttpServer, Str, Handler -> HttpServer
	get = |{ routes }, path, handler| { routes: routes.append({ path, handler }) }

	text : Str -> Response
	text = |body| { status: 200, body }

	serve! : HttpServer, Str => Try({}, Str)
	serve! = |server, address| HttpListener.listen!(address, Box.box(|path| dispatch!(server, path)))

	dispatch! : HttpServer, Request => Response
	dispatch! = |{ routes }, path| {
		for route in routes {
			if route.path == path {
				handler! = route.handler
				return handler!(path)
			}
		}
		{ status: 404, body: "Not found" }
	}
}
