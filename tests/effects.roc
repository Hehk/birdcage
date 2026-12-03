app [main!] { pf: platform "../platform/main.roc" }

import pf.Env
import pf.File
import pf.Process
import pf.Random
import pf.Sqlite
import pf.Stderr

check! = |root| {
	_ = File.create_new!("${root}/note", "initial").map_err(|e| e.detail)?
	_ = File.write_beneath!(root, "note", "replacement").map_err(|e| e.detail)?
	if File.read_beneath!(root, "note") != Ok("replacement") {
		return Err("replace")
	}
	if File.read_beneath!(root, "link").is_ok() or File.write_beneath!(root, "link", "no").is_ok() {
		return Err("symlink accepted")
	}
	if File.read_beneath!(root, "large").is_ok() {
		return Err("read limit")
	}
	if File.read_beneath!(root, "../note").is_ok() {
		return Err("parent path accepted")
	}
	out = Process.run!("sh", ["-c", "printf '%s' \"$1\"; printf ' err' >&2; exit 7", "sh", "one argument"])?
	if out != { status: 7, output: "one argument err", truncated: False } {
		return Err("argv/status/output")
	}
	large = Process.run!("head", ["-c", "70000", "/dev/zero"])?
	if !large.truncated or large.output.count_utf8_bytes() != 65536 {
		return Err("capture limit")
	}
	if Env.var!("BIRDCAGE_UTF8_TEST") != Ok("🦜") {
		return Err("environment")
	}
	bytes = Random.bytes!(32).map_err(|RandomFailure(detail)| detail)?
	if bytes.len() != 32 {
		return Err("random bytes")
	}
	db = Sqlite.open!(":memory:").map_err(|_| "open")?
	stmt = Sqlite.prepare!(db, "select ?1").map_err(|_| "prepare")?
	_ = Sqlite.bind_text!(stmt, 1, "long enough for a heap string").map_err(|_| "bind")?
	if Sqlite.close!(db).is_ok() {
		return Err("closed busy db")
	}
	if Sqlite.step!(stmt) != Ok(Row) or Sqlite.column_text!(stmt, 0) != Ok("long enough for a heap string") {
		return Err("query")
	}
	_ = Sqlite.finalize!(stmt).map_err(|_| "finalize")?
	if Sqlite.step!(stmt) != Err(InvalidStatement) {
		return Err("stale statement")
	}
	_ = Sqlite.close!(db).map_err(|_| "close")?
	Ok({})
}

main! = |args| match args {
	[root] => match check!(root) {
		Ok({}) => 0
		Err(detail) => {
			Stderr.line!(detail)
			1
		}
	}
	_ => 2
}
