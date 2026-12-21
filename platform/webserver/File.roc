File := [].{
	TempDirError : [NotFound, PermissionDenied, AlreadyExists, IoFailure(Str)]
	temp_dir! : Str => Try(Str, TempDirError)

	RemoveTreeError : [PermissionDenied, IoFailure(Str)]
	remove_tree! : Str => Try({}, RemoveTreeError)

	DirectoryError : [NotFound, PermissionDenied, InvalidInput, IoFailure(Str)]
	create_dir_all! : Str => Try({}, DirectoryError)

	RealPathError : [NotFound, PermissionDenied, InvalidUtf8, IoFailure(Str)]
	real_path! : Str => Try(Str, RealPathError)

	LockError : [AlreadyLocked, NotFound, PermissionDenied, InvalidInput, IoFailure(Str)]
	lock_until_exit! : Str => Try({}, LockError)

	ReadError : [NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure(Str)]
	read_bytes! : Str, U64 => Try(List(U8), ReadError)

	WriteError : [NotFound, PermissionDenied, FileTooBig, IoFailure(Str)]
	write! : Str, List(U8) => Try({}, WriteError)

	ReadBeneathError : [NotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str)]
	read_beneath! : Str, Str, U64 => Try(Str, ReadBeneathError)

	ReplaceBeneathError : [ParentNotFound, InvalidPath, PermissionDenied, WriteFailed(Str)]
	replace_beneath! : Str, Str, Str => Try({}, ReplaceBeneathError)
}
