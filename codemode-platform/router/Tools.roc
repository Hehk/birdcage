# Return Try(Str, _) from main!. Use ? to propagate tool errors or match them to recover.
# Encoded requests are limited to 16 KiB. Successful sends stay queued even if a later call fails.
import Wire

Tools := [].{

	## List up to 20 live worker sessions, active first, with IDs and context. Returns a JSON array.
	sessions_list! : () => Try(Str, [StorageFailed(Str)])
	sessions_list! = || Wire.sessions_list!().map_err(Wire.decode)

	## Find live sessions by ID or literal text in titles, summaries, or message history (ASCII case-insensitive).
	sessions_search! : Str => Try(Str, [StorageFailed(Str), RequestTooLarge])
	sessions_search! = |query| Wire.sessions_search!(query).map_err(Wire.decode)

	## Read dialogue from a window of turns: session ID, zero-based offset from oldest, count (1–20).
	## Returns ordered JSON rows with turn_id, kind and content excerpts, up to 16 KiB.
	sessions_read! : Str, U32, U32 => Try(Str, [SessionNotFound, InvalidTurnCount, StorageFailed(Str), RequestTooLarge])
	sessions_read! = |id, offset, count| Wire.sessions_read!(id, offset, count).map_err(Wire.decode)

	## Start a worker with this instruction. Returns its new session ID.
	create_session! : Str => Try(Str, [EmptyInstruction, IdGenerationFailed(Str), StorageFailed(Str), RequestTooLarge])
	create_session! = |text| Wire.create_session!(text).map_err(Wire.decode)

	## Send a message (session ID, text). Wakes an idle worker; an active worker reads it before its next model call. Returns the session ID.
	send_to_session! : Str, Str => Try(Str, [SessionNotFound, EmptyMessage, StorageFailed(Str), RequestTooLarge])
	send_to_session! = |id, text| Wire.send_to_session!(id, text).map_err(Wire.decode)
}
