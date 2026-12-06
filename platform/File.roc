File := [].{
	ErrorKind : [NotFound, PermissionDenied, ConnectionRefused, ConnectionReset, ConnectionAborted, NotConnected, AddrInUse, AddrNotAvailable, BrokenPipe, AlreadyExists, WouldBlock, InvalidInput, InvalidData, TimedOut, WriteZero, Interrupted, Unsupported, UnexpectedEof, OutOfMemory, Other]
	Error : { kind : ErrorKind, os_code : [OsCode(I32), NoOsCode], detail : Str }

	create_dir_all! : Str => Try({}, Error)
	lock_until_exit! : Str => Try({}, Error)
}
