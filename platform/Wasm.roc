Wasm := [].{
	Resume : U64
	Step : [Next({ request : Str, resume : Resume }), Done(Try(Str, Str))]

	## Call the guest's run export. The named host import suspends it with a request.
	eval! : List(U8), { namespace : Str, name : Str } => Try(Step, [InvalidModule(Str), InitializationFailed(Str), TooManyInvocations, ResumeLimit, UnexpectedYield])

	## Consume the current handle and run to the next request or to completion.
	resume! : Resume, Try(Str, Str) => Try(Step, [InvalidResume, ResumeLimit, UnexpectedYield])

	## Release a suspended invocation instead of resuming it.
	cancel! : Resume => Try({}, [InvalidResume])
}
