HttpListener := [].{
	Request : { method : Str, path : Str, body : Str, authorization : Str }
	Response : { status : U16, body : Str, content_type : Str }
	listen! : Str, Box(Request => Response) => Try({}, Str)
}
