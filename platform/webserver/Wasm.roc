Wasm := [].{
	Resume : U64
	Step : [Next({ request : Str, resume : Resume }), Done(Try(Str, Str))]

	HostImport : { namespace : Str, name : Str }
	EvalError : [InvalidModule(Str), InitializationFailed(Str), TooManyInvocations, ResumeLimit, UnexpectedYield]

	## Call the guest's run export. The named host import suspends it with a request.
	eval! : List(U8), HostImport => Try(Step, EvalError)

	ResumeError : [InvalidResume, ResumeLimit, UnexpectedYield]

	## Consume the current handle and run to the next request or to completion.
	resume! : Resume, Try(Str, Str) => Try(Step, ResumeError)

	## Release a suspended invocation instead of resuming it.
	cancel! : Resume => Try({}, [InvalidResume])
}
