Runner := [].{
	open! : Str, Str, Str => Try({ handle : U64, history : Str }, Str)
	next! : U64 => Try({ kind : Str, value : Str }, Str)
	reply! : U64, Bool, Str => Try({}, Str)
	append! : U64, Str => Try({}, Str)
	close! : U64 => {}
}
