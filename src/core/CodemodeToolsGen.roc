# Generated from codemode-platform/Tools.roc by scripts/build.roc.
CodemodeToolsGen := [].{
	tool : Str
	tool = "import Request\n\n# Return Try(Str, Str) from main!. Calls run in order; unfinished effects may repeat after a crash.\nTools := [].{\n\n\t## Read a workspace-relative UTF-8 file (64 KiB maximum).\n\tread! : Str => Try(Str, Str)\n\n\t## Create or replace a UTF-8 file. Its parent directory must exist.\n\twrite! : Str, Str => Try(Str, Str)\n\twrite! = |path, content| Request.call!(Json.to_str({ write: { path, content } }))\n\n\t## Replace exactly one match in a workspace file.\n\tedit! : Str, Str, Str => Try(Str, Str)\n\tedit! = |path, oldText, newText| Request.call!(Json.to_str({ edit: { path, oldText, newText } }))\n\n\t## Run Bash in the workspace without external network access. Returns status and bounded combined output (30s timeout).\n\tbash! : Str => Try(Str, Str)\n\tbash! = |command| Request.call!(Json.to_str({ bash: command }))\n}\n"
}
