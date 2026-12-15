import Headers
import Http
import QueryParams

HttpListener := [].{
	Method : [Get, Head, Post, Put, Delete, Connect, Options, Trace, Patch, Query]
	Response : { status : U16, body : Str, content_type : Str }

	RawRequest : { method : Method, path : Str, query : Str, body : Str, headers : List(Http.Header) }
	ListenError : [InvalidAddress(Str), BindFailed(Str), SchedulingFailed(Str)]
	listen_raw! : Str, Box(RawRequest => Response), Box(() => {}) => Try({}, ListenError)

	Request : { method : Method, path : Str, query : Dict(Str, Str), body : Str, headers : Headers }
	listen! : Str, Box(Request => Response), Box(() => {}) => Try({}, ListenError)
	listen! = |address, callback, on_stop| HttpListener.listen_raw!(
		address,
		Box.box(
			|{ method, path, query, body, headers }| {
				params = match QueryParams.parse(query) {
					Ok(value) => value
					Err(InvalidEncoding) => return bad_request("Invalid query encoding")
					Err(DuplicateParameter) => return bad_request("Duplicate query parameter")
				}
				callback.unbox()({ method, path, query: params, body, headers: Headers.from_list(headers) })
			},
		),
		on_stop,
	)
}

bad_request : Str -> HttpListener.Response
bad_request = |body| { status: 400, body, content_type: "text/plain; charset=utf-8" }
