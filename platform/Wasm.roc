Wasm := [].{
	Resume : U64
	Step : [Next({ request : Str, resume : Resume }), Done(Try(Str, Str))]

	Agent : [Router, Worker]

	source_hash! : Str => Str

	## Compile a codemode main! body against the selected agent platform.
	CompileError : [CompilationFailure(Str), CompilerUnavailable(Str)]
	compile! : Agent, Str => Try(List(U8), CompileError)

	## Run to the first tool request or to completion.
	eval! : List(U8) => Try(Step, Str)

	## Consume the current handle and run to the next tool request or to completion.
	resume! : Resume, Try(Str, Str) => Try(Step, Str)

	## Release a suspended invocation instead of resuming it.
	cancel! : Resume => Try({}, Str)
}
