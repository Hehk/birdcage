import Headers
import Http
import QueryParams

HttpListener :: U64.{
	Method : [Get, Head, Post, Put, Delete, Connect, Options, Trace, Patch, Query]
	Response : { status : U16, body : Str, content_type : Str }

	RawRequest : { method : Method, path : Str, query : Str, body : Str, headers : List(Http.Header) }
	BindError : [InvalidAddress(Str), BindFailed(Str)]
	bind! : Str => Try(HttpListener, BindError)
	close! : HttpListener => {}
	serve_raw! : HttpListener, Box(RawRequest => Response) => Try({}, Str)

	Request : { method : Method, path : Str, query : Dict(Str, Str), body : Str, headers : Headers }
	serve! : HttpListener, (Request => Response) => Try({}, Str)
	serve! = |listener, handler!| HttpListener.serve_raw!(
		listener,
		Box.box(
			|{ method, path, query, body, headers }| {
				params = match QueryParams.parse(query) {
					Ok(value) => value
					Err(InvalidEncoding) => return bad_request("Invalid query encoding")
					Err(DuplicateParameter) => return bad_request("Duplicate query parameter")
				}
				handler!({ method, path, query: params, body, headers: Headers.from_list(headers) })
			},
		),
	)
}

bad_request : Str -> HttpListener.Response
bad_request = |body| { status: 400, body, content_type: "text/plain; charset=utf-8" }
