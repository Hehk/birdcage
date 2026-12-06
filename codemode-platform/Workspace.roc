import Request

Workspace := [].{
	read! : Str => Try(Str, Str)

	write! : Str, Str => Try(Str, Str)
	write! = |path, content| Request.call!(Json.to_str({ write: { path, content } }))

	edit! : Str, Str, Str => Try(Str, Str)
	edit! = |path, oldText, newText| Request.call!(Json.to_str({ edit: { path, oldText, newText } }))

	bash! : Str => Try(Str, Str)
	bash! = |command| Request.call!(Json.to_str({ bash: command }))
}
