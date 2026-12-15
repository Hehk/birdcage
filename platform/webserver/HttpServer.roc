import HttpListener

HttpServer := [].{
	Method : HttpListener.Method
	Request : HttpListener.Request
	Response : HttpListener.Response
	Handler : Request => Response

	listen! : Str, Handler, (() => {}) => Try({}, HttpListener.ListenError)
	listen! = |address, handler!, on_stop!| HttpListener.listen!(address, Box.box(handler!), Box.box(on_stop!))

	text : Str -> Response
	text = |body| plain(200, body)

	plain : U16, Str -> Response
	plain = |status, body| { status, body, content_type: "text/plain; charset=utf-8" }

	json : Str -> Response
	json = |body| { status: 200, body, content_type: "application/json" }
}
