import Request

# Return Try(Str, Str) from main!. Calls run in order; unfinished effects may repeat after a crash.
Tools := [].{

	## Read a workspace-relative UTF-8 file (64 KiB maximum).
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
	write! = |path, content| Request.call!(Json.to_str({ write: { path, content } }))

	## Replace exactly one match in a workspace file.
	edit! : Str, Str, Str => Try(Str, Str)
	edit! = |path, oldText, newText| Request.call!(Json.to_str({ edit: { path, oldText, newText } }))

	## Run Bash in the workspace without external network access. Returns status and bounded combined output (30s timeout).
	bash! : Str => Try(Str, Str)
	bash! = |command| Request.call!(Json.to_str({ bash: command }))
}
