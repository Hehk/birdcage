File := [].{
	Failure(kind) : { kind : kind, os_code : [OsCode(I32), NoOsCode], detail : Str }
	DirectoryError : Failure([NotFound, PermissionDenied, InvalidInput, IoFailure])
	LockError : Failure([AlreadyLocked, NotFound, PermissionDenied, InvalidInput, IoFailure])
	ReadError : Failure([NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure])

	temp_dir! : Str => Try(Str, Failure([NotFound, PermissionDenied, AlreadyExists, IoFailure]))
	remove_tree! : Str => Try({}, Failure([PermissionDenied, IoFailure]))
	real_path! : Str => Try(Str, Failure([NotFound, PermissionDenied, InvalidUtf8, IoFailure]))
	write! : Str, List(U8) => Try({}, Failure([NotFound, PermissionDenied, FileTooBig, IoFailure]))
	read_bytes! : Str, U64 => Try(List(U8), ReadError)
	create_dir_all! : Str => Try({}, DirectoryError)
	create_dir_all_synced! : Str => Try({}, DirectoryError)
	lock_until_exit! : Str => Try({}, LockError)
	read_synced_bytes! : Str, U64 => Try(List(U8), ReadError)
	create_synced! : Str, List(U8) => Try({}, Failure([NotFound, PermissionDenied, InvalidInput, AlreadyExists, FileTooBig, IoFailure]))
	append_synced! : Str, Str, U64 => Try({}, Failure([NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure]))
	shrink_synced! : Str, U64 => Try({}, Failure([NotFound, PermissionDenied, InvalidInput, NotRegularFile, InvalidLength, IoFailure]))

	ReadBeneathError : [NotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str)]
	ReplaceBeneathError : [ParentNotFound, InvalidPath, PermissionDenied, WriteFailed(Str)]
	read_beneath! : Str, Str, U64 => Try(Str, ReadBeneathError)
	replace_beneath! : Str, Str, Str => Try({}, ReplaceBeneathError)
}
