Sandbox := [].{
	bash! : Str, Str, U64 => Try({ status : U8, output : Str, truncated : Bool }, Str)
}
