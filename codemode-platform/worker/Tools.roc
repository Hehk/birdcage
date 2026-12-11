# Return Try(Str, Str) from main!. Calls run in order; unfinished effects may repeat after a crash.
# Encoded requests and tool replies are limited to 16 KiB.
Tools := [].{

	## Read a workspace-relative UTF-8 file (16 KiB maximum).
	read! : Str => Try(Str, Str)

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
	write! : Str, Str => Try(Str, Str)

	## Replace exactly one match in a workspace file.
	edit! : Str, Str, Str => Try(Str, Str)

	## Queue a summary for the router and wake it. Returns its message ID. Finishing without a summary is quiet.
	send_summary! : Str => Try(Str, Str)

	## Run Bash in the workspace without external network access. Returns status and bounded combined output (30s timeout).
	bash! : Str => Try(Str, Str)
}
