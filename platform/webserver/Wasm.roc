Wasm := [].{
	Resume : U64
	Step : [Next({ request : Str, resume : Resume }), Done(Try(Str, Str))]

	HostImport : { namespace : Str, name : Str }
	EvalError : [InvalidModule(Str), InitializationFailed(Str), TooManyInvocations, ResumeLimit, UnexpectedYield]

	## Encode an interpreter recipe for role 0 (worker) or 1 (router).
	prepare_interpreter! : U8, Str => Try(List(U8), Str)

	## Run a direct module or an interpreter recipe. The named import suspends a direct module with a request.
	eval! : List(U8), HostImport, U8 => Try(Step, EvalError)

	ResumeError : [InvalidResume, ResumeLimit, UnexpectedYield]

	## Consume the current handle and run to the next request or to completion.
	resume! : Resume, Try(Str, Str) => Try(Step, ResumeError)

	## Release a suspended invocation instead of resuming it.
	cancel! : Resume => Try({}, [InvalidResume])
}
