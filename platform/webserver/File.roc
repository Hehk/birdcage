File := [].{
	TempDirError : [NotFound, PermissionDenied, AlreadyExists, IoFailure(Str)]
	temp_dir! : Str => Try(Str, TempDirError)

	RemoveTreeError : [PermissionDenied, IoFailure(Str)]
	remove_tree! : Str => Try({}, RemoveTreeError)

	DirectoryError : [NotFound, PermissionDenied, InvalidInput, IoFailure(Str)]
	create_dir_all! : Str => Try({}, DirectoryError)
	create_dir_all_synced! : Str => Try({}, DirectoryError)

	RealPathError : [NotFound, PermissionDenied, InvalidUtf8, IoFailure(Str)]
	real_path! : Str => Try(Str, RealPathError)

	LockError : [AlreadyLocked, NotFound, PermissionDenied, InvalidInput, IoFailure(Str)]
	lock_until_exit! : Str => Try({}, LockError)

	ReadError : [NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure(Str)]
	read_bytes! : Str, U64 => Try(List(U8), ReadError)
	read_synced_bytes! : Str, U64 => Try(List(U8), ReadError)

	WriteError : [NotFound, PermissionDenied, FileTooBig, IoFailure(Str)]
	write! : Str, List(U8) => Try({}, WriteError)

	CreateSyncedError : [NotFound, PermissionDenied, InvalidInput, AlreadyExists, FileTooBig, IoFailure(Str)]
	create_synced! : Str, List(U8) => Try({}, CreateSyncedError)

	AppendSyncedError : [NotFound, PermissionDenied, InvalidInput, NotRegularFile, FileTooBig, IoFailure(Str)]
	append_synced! : Str, Str, U64 => Try({}, AppendSyncedError)

	ShrinkSyncedError : [NotFound, PermissionDenied, InvalidInput, NotRegularFile, InvalidLength, IoFailure(Str)]
	shrink_synced! : Str, U64 => Try({}, ShrinkSyncedError)

	ReadBeneathError : [NotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str)]
	read_beneath! : Str, Str, U64 => Try(Str, ReadBeneathError)

	ReplaceBeneathError : [ParentNotFound, InvalidPath, PermissionDenied, WriteFailed(Str)]
	replace_beneath! : Str, Str, Str => Try({}, ReplaceBeneathError)
}
