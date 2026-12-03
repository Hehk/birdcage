import Stderr

Task := [].{
	try_run! : Box(() => {}) => Try({}, Str)
	run! : (() => {}) => {}
	run! = |callback| match Task.try_run!(Box.box(callback)) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Task rejected: ${detail}")
	}
	reserve! : () => Try(U64, Str)
	start! : U64, Box(() => {}) => {}
	after! = |prepare!, work!| {
		slot = Task.reserve!().map_err(|detail| Rejected(detail))?
		match prepare!() {
			Ok(value) => {
				Task.start!(slot, Box.box(|| work!(value)))
				Ok(value)
			}
			Err(reason) => {
				Task.start!(slot, Box.box(|| {}))
				Err(PrepareFailed(reason))
			}
		}
	}
	exclusive_boxed! : Str, Box(() => {}) => {}
	exclusive! = |key, work!| Task.exclusive_boxed!(key, Box.box(work!))
	sleep! : U64 => {}
}
