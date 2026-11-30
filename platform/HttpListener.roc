HttpListener := [].{
	listen! : Str, Box(Str => { status : U16, body : Str }) => Try({}, Str)
}
