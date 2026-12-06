Process := [].{
	Output : { status : I32, output : Str, truncated : Bool }
	workspace_bash! : Str, Str => Try(Output, Str)
	run! : Str, List(Str) => Try(Output, Str)
}
