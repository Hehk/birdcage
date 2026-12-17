# Router main! returns Try(Str, _). Successful sends stay queued even if a later call fails.
Tools := [].{

	## List up to 20 live worker sessions, active first, with IDs and context. Returns a JSON array.
	sessions_list! : () => Try(Str, Str)

	## Find live sessions by ID or literal text in titles, summaries, or message history (ASCII case-insensitive).
	sessions_search! : Str => Try(Str, Str)

	## Read worker dialogue by session ID and cursor. Pass "" to start, then pass the returned next_cursor until it is "".
	## Returns JSON { entries, next_cursor }. Entries contain event_id, turn_id, kind, phase, and content, all strings.
	## turn_id and phase are "" when absent. Join consecutive content fragments with the same event_id, without a separator.
	sessions_read! : Str, Str => Try(Str, Str)

	## Start a worker with this instruction. Returns its new session ID.
	create_session! : Str => Try(Str, Str)

	## Send a message (session ID, text). Wakes an idle worker; an active worker reads it before its next model call. Returns the session ID.
	send_to_session! : Str, Str => Try(Str, Str)
}
