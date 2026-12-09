Workspace := [].{
	read! : Str, Str => Try(Str, Str)
	write! : Str, Str, Str => Try(Str, Str)
	edit! : Str, Str, Str, Str => Try(Str, Str)
	bash! : Str, Str => Try(Str, Str)
}
