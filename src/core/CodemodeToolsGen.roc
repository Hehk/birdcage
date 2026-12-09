# Generated from codemode-platform/wasm/Tools.roc by scripts/build.roc.
CodemodeToolsGen := [].{
	tool : Str
	tool = "# Return Try(Str, Str) from main!. Calls run in order; unfinished effects may repeat after a crash.\n# Encoded requests and tool replies are limited to 16 KiB.\nTools := [].{\n\n\t## Read a workspace-relative UTF-8 file.\n\tread! : Str => Try(Str, Str)\n\n\t## Create or replace a UTF-8 file. Its parent directory must exist.\n\twrite! : Str, Str => Try(Str, Str)\n\n\t## Replace exactly one match in a workspace file.\n\tedit! : Str, Str, Str => Try(Str, Str)\n\n\t## Run Bash in the workspace without external network access. Returns status and bounded combined output (30s timeout).\n\tbash! : Str => Try(Str, Str)\n}\n"
}
