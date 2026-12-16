Task := [].{
	ScheduleError : [QueueFull, OutOfMemory, ConcurrencyUnavailable]
	run_boxed! : Box(() => {}) => Try({}, ScheduleError)
	run! : (() => {}) => Try({}, ScheduleError)
	run! = |callback| Task.run_boxed!(Box.box(callback))

	sleep! : U64 => {}
}
