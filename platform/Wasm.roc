Wasm := [].{
	Resume : U64
	Step : [Next({ request : Str, resume : Resume }), Done(Try(Str, Str))]

	## Compile a codemode main! body in the compiler sandbox.
	CompileError : [CompilationFailure(Str), CompilerUnavailable(Str)]
	compile! : Str => Try(List(U8), CompileError)

	## Run to the first tool request or to completion.
	eval! : List(U8) => Try(Step, Str)

	## Consume the current handle and run to the next tool request or to completion.
	resume! : Resume, Try(Str, Str) => Try(Step, Str)

	## Release a suspended invocation instead of resuming it.
	cancel! : Resume => Try({}, Str)
}
