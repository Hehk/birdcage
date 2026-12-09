File := [].{
	ErrorKind : [NotFound, PermissionDenied, ConnectionRefused, ConnectionReset, ConnectionAborted, NotConnected, AddrInUse, AddrNotAvailable, BrokenPipe, AlreadyExists, WouldBlock, InvalidInput, InvalidData, TimedOut, WriteZero, Interrupted, Unsupported, UnexpectedEof, OutOfMemory, Other]
	Error : { kind : ErrorKind, os_code : [OsCode(I32), NoOsCode], detail : Str }

	create_dir_all! : Str => Try({}, Error)
	create_dir_all_synced! : Str => Try({}, Error)
	lock_until_exit! : Str => Try({}, Error)
	read_synced_text! : Str, U64 => Try(Str, Error)
	read_synced_bytes! : Str, U64 => Try(List(U8), Error)
	create_synced! : Str, List(U8) => Try({}, Error)
	append_synced! : Str, Str, U64 => Try({}, Error)
	shrink_synced! : Str, U64 => Try({}, Error)

	read_beneath! : Str, Str, U64 => Try(Str, Str)
	replace_beneath! : Str, Str, Str => Try({}, Str)
}
