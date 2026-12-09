# Return Try(Str, Str) from main!. Calls run in order; unfinished effects may repeat after a crash.
# Encoded requests and tool replies are limited to 16 KiB.
Tools := [].{

	## Read a workspace-relative UTF-8 file.
	read! : Str => Try(Str, Str)

	## Create or replace a UTF-8 file. Its parent directory must exist.
	write! : Str, Str => Try(Str, Str)

	## Replace exactly one match in a workspace file.
	edit! : Str, Str, Str => Try(Str, Str)

	## Run Bash in the workspace without external network access. Returns status and bounded combined output (30s timeout).
	bash! : Str => Try(Str, Str)
}
