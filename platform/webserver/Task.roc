Task := [].{
	ScheduleError : [QueueFull, OutOfMemory, ConcurrencyUnavailable]
	run_boxed! : Box(() => {}) => Try({}, ScheduleError)
	run! : (() => {}) => Try({}, ScheduleError)
	run! = |callback| Task.run_boxed!(Box.box(callback))
	reserve! : () => Try(U64, ScheduleError)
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

	# Casts wait only for queue space. Calls also wait for a reply from the single receiver.
	cast! : Str => Try({}, [Closed])
	call! : Str => Try(Str, [Closed])
	receive! : () => Try({ message : Str, needs_reply : Bool }, [Closed])
	reply! : Str => {}

	sleep! : U64 => {}
}
