Process := [].{
	Output : { status : I32, output : Str, truncated : Bool }
	run! : Str, List(Str) => Try(Output, Str)
}
