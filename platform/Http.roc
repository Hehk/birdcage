Http := [].{
	Header : { name : Str, value : Str }
	Request : { method : Str, url : Str, headers : List(Header), body : List(U8), timeout_ms : U64 }
	Response : { status : U16, headers : List(Header), body : List(U8) }

	SendError : [InvalidRequest(Str), Timeout, InvalidResponse(Str), TransportFailed(Str)]
	send! : Request => Try(Response, SendError)
}
