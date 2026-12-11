# Router main! returns Try(Str, Str). Successful sends stay queued even if a later call fails.
Tools := [].{

	## List up to 20 live worker sessions, active first, with IDs and context. Returns a JSON array.
	sessions_list! : () => Try(Str, Str)

	## Find live sessions by ID or literal text in titles, summaries, or message history (ASCII case-insensitive).
	sessions_search! : Str => Try(Str, Str)

	## Read dialogue from a window of turns: session ID, zero-based offset from oldest, count (1–20).
	## Returns ordered JSON rows with turn_id, kind and content excerpts, up to 16 KiB.
	sessions_read! : Str, U32, U32 => Try(Str, Str)

	## Start a worker with this instruction. Returns its new session ID.
	create_session! : Str => Try(Str, Str)

	## Queue an instruction now (session ID, instruction). Returns the session ID.
	send_to_session! : Str, Str => Try(Str, Str)

	## Correct the active turn found by sessions_list! or sessions_search! (session ID, active turn ID, instruction).
	correct_session! : Str, Str, Str => Try(Str, Str)
}
