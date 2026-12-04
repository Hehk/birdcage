File := [].{
	ErrorKind : [NotFound, PermissionDenied, ConnectionRefused, ConnectionReset, ConnectionAborted, NotConnected, AddrInUse, AddrNotAvailable, BrokenPipe, AlreadyExists, WouldBlock, InvalidInput, InvalidData, TimedOut, WriteZero, Interrupted, Unsupported, UnexpectedEof, OutOfMemory, Other]
	Error : { kind : ErrorKind, os_code : [OsCode(I32), NoOsCode], detail : Str }

	directory_path! : Str => Try(Str, Error)
	read! : Str => Try(Str, Error)
	read_beneath! : Str, Str => Try(Str, Error)
	write_beneath! : Str, Str, Str => Try({}, Error)
	write! : Str, Str => Try({}, Error)
	create_dir_all! : Str => Try({}, Error)
	append! : Str, Str => Try({}, Error)
	create_new! : Str, Str => Try({}, Error)
	lock_until_exit! : Str => Try({}, Error)
	list_files! : Str => Try(List(Str), Error)
	list_directories! : Str => Try(List(Str), Error)
}
