# Return Try(Str, _) from main!. Use ? to propagate tool errors or match them to recover.
# Calls run in order; unfinished effects may repeat after a crash.
# Encoded requests and tool replies are limited to 16 KiB.
import Wire

Tools := [].{

	## Read a workspace-relative UTF-8 file (16 KiB maximum).
	read! : Str => Try(Str, [NotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str), RequestTooLarge])
	read! = |path| Wire.read!(path).map_err(Wire.decode)

	## Create or replace a UTF-8 file. Its parent directory must exist.
	## For multiline content, prefix each line with two backslashes. Example main! body:
	## manifest =
	##     \\{
	##     \\  "name": "simple-react-todo",
	##     \\  "private": true,
	##     \\  "scripts": { "dev": "vite" }
	##     \\}
	## _ = Tools.write!("package.json", manifest)?
	## Tools.read!("package.json")
	write! : Str, Str => Try(Str, [ParentNotFound, InvalidPath, PermissionDenied, WriteFailed(Str), RequestTooLarge])
	write! = |path, content| Wire.write!(path, content).map_err(Wire.decode)

	## Replace exactly one match in a UTF-8 workspace file (64 KiB maximum before editing).
	edit! : Str, Str, Str => Try(Str, [NotFound, ParentNotFound, InvalidPath, PermissionDenied, InvalidUtf8, FileTooBig, ReadFailed(Str), EmptyMatch, MatchNotFound, MultipleMatches, WriteFailed(Str), RequestTooLarge])
	edit! = |path, old, new| Wire.edit!(path, old, new).map_err(Wire.decode)

	## Queue a summary for the router and wake it. Returns its message ID. Finishing without a summary is quiet.
	send_summary! : Str => Try(Str, [EmptySummary, StorageFailed(Str), RequestTooLarge])
	send_summary! = |text| Wire.send_summary!(text).map_err(Wire.decode)

	## Run Bash in the workspace without external network access. Returns status and bounded combined output (30s timeout).
	bash! : Str => Try(Str, [InvalidCommand, SandboxUnavailable(Str), ExecutionFailed(Str), RequestTooLarge])
	bash! = |command| Wire.bash!(command).map_err(Wire.decode)
}
