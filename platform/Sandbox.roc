Sandbox := [].{
	Output : { status : U8, output : Str, truncated : Bool }
	BashError : [InvalidCommand, SandboxUnavailable(Str), ExecutionFailed(Str)]
	bash! : Str, Str, U64 => Try(Output, BashError)
}
