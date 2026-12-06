Runner := [].{
	open! : Str, Str, Str => Try({ handle : U64, history : Str }, Str)
	Frame : [Read(Str), Call(Str), Returned(Str), Failed(Str)]
	next! : U64 => Try(Frame, Str)
	reply! : U64, Bool, Str => Try({}, Str)
	append! : U64, Str => Try({}, Str)
	close! : U64 => {}
}
