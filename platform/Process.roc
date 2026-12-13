Process := [].{
	Options : {
		directory : Str,
		env : List({ name : Str, value : Str }),
		timeout_ms : U64,
		cpu_seconds : U64,
		memory_bytes : U64,
		file_bytes : U64,
		output_bytes : U64,
	}

	Output : { status : U8, output : List(U8) }
	RunError : [InvalidArguments(Str), SpawnFailed(Str), WaitFailed(Str), ResourceLimitFailed, ChildSignaled, OutputFailed(Str)]

	## Run without a shell or stdin. Only the supplied environment is passed on.
	## Output is the bounded prefix of combined stdout and stderr.
	run! : List(Str), Options => Try(Output, RunError)

	monotonic_ms! : () => U64
}
