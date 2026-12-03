import Stderr

Task := [].{
	try_run! : Box(() => {}) => Try({}, Str)
	run! : (() => {}) => {}
	run! = |callback| match Task.try_run!(Box.box(callback)) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Task rejected: ${detail}")
	}
	sleep! : U64 => {}
}
