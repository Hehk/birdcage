File := [].{
	DirectoryError : [NotFound, PermissionDenied, InvalidInput, IoFailure(Str)]
	LockError : [AlreadyLocked, NotFound, PermissionDenied, InvalidInput, IoFailure(Str)]
	ReadError : [NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure(Str)]

	temp_dir! : Str => Try(Str, [NotFound, PermissionDenied, AlreadyExists, IoFailure(Str)])
	remove_tree! : Str => Try({}, [PermissionDenied, IoFailure(Str)])
	real_path! : Str => Try(Str, [NotFound, PermissionDenied, InvalidUtf8, IoFailure(Str)])
	write! : Str, List(U8) => Try({}, [NotFound, PermissionDenied, FileTooBig, IoFailure(Str)])
	read_bytes! : Str, U64 => Try(List(U8), ReadError)
	create_dir_all! : Str => Try({}, DirectoryError)
	create_dir_all_synced! : Str => Try({}, DirectoryError)
	lock_until_exit! : Str => Try({}, LockError)
	read_synced_bytes! : Str, U64 => Try(List(U8), ReadError)
	create_synced! : Str, List(U8) => Try({}, [NotFound, PermissionDenied, InvalidInput, AlreadyExists, FileTooBig, IoFailure(Str)])
	append_synced! : Str, Str, U64 => Try({}, [NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure(Str)])
	shrink_synced! : Str, U64 => Try({}, [NotFound, PermissionDenied, InvalidInput, NotRegularFile, InvalidLength, IoFailure(Str)])

	ReadBeneathError : [NotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str)]
	ReplaceBeneathError : [ParentNotFound, InvalidPath, PermissionDenied, WriteFailed(Str)]
	read_beneath! : Str, Str, U64 => Try(Str, ReadBeneathError)
	replace_beneath! : Str, Str, Str => Try({}, ReplaceBeneathError)
}
