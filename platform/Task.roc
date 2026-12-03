import Stderr

Task := [].{
	try_run! : Box(() => {}) => Try({}, Str)
	run! : Box(() => {}) => {}
	run! = |callback| match Task.try_run!(callback) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Task rejected: ${detail}")
	}
	sleep! : U64 => {}
}
