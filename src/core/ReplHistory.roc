import pf.File
import pf.Hash

ReplHistory := [].{
	Outcome : Try(Str, Str)

	bundle_limit : U64
	bundle_limit = 1024 * 1024

	valid_bundle : List(U8) -> Bool
	valid_bundle = |bundle| bundle.take_first(8) == [0, 97, 115, 109, 1, 0, 0, 0]

	# Keep the previous JSONL byte budget without storing the JSON lines.
	line_bytes : Outcome -> I64
	line_bytes = |outcome| {
		row : { v : U8, ok : Bool, text : Str }
		row = match outcome {
			Ok(text) => { v: 1, ok: True, text }
			Err(text) => { v: 1, ok: False, text }
		}
		Json.to_str(row).to_utf8().len().to_i64_wrap() + 1
	}

	read_legacy! : Str, I64, Str => Try([Missing, Found({ bundle : List(U8), replies : List(Outcome) })], Str)
	read_legacy! = |repl_dir, event_id, source| {
		hash = Hash.sha256!(source.to_utf8())
		directory = "${repl_dir}/${event_id.to_str()}-${hash}"
		wasm = read_optional!("${directory}/repl.wasm", bundle_limit)?
		journal = read_optional!("${directory}/repl.jsonl", 8 * 1024 * 1024)?
		match (wasm, journal) {
			(None, None) => Ok(Missing)
			(None, Some(_)) => Err("Journal exists without its Wasm bundle")
			(Some(bundle), _) if !valid_bundle(bundle) => Err("Invalid legacy Wasm bundle")
			(Some(bundle), None) => Ok(Found({ bundle, replies: [] }))
			(Some(bundle), Some(bytes)) => Ok(Found({ bundle, replies: decode(bytes)? }))
		}
	}
}

read_optional! = |path, limit| match File.read_bytes!(path, limit) {
	Ok(bytes) => Ok(Some(bytes))
	Err(NotFound) => Ok(None)
	Err(error) => Err("Read ${path}: ${Str.inspect(error)}")
}

decode : List(U8) -> Try(List(ReplHistory.Outcome), Str)
decode = |bytes| {
	var $end = bytes.len()
	while $end > 0 {
		if bytes.get($end - 1) == Ok(10) {
			break
		}
		$end = $end - 1
	}
	# The torn final line may end inside a UTF-8 character.
	history = Str.from_utf8(bytes.take_first($end)).map_err(|_| "Invalid UTF-8 in journal")?
	lines = history.split_on("\n")
	var $replies = []
	for line in lines.drop_last(1) {
		row : Try({ v : U8, ok : Bool, text : Str }, _)
		row = Json.parse(line)
		reply = match row {
			Ok({ v: 1, ok: True, text }) => Ok(text)
			Ok({ v: 1, ok: False, text }) => Err(text)
			_ => return Err("Invalid journal line")
		}
		$replies = $replies.append(reply)
	}
	Ok($replies)
}

expect decode("{\"v\":1,\"ok\":true,\"text\":\"a\\nb\"}\n{\"v\":1,\"ok\":false,\"text\":\"missing\"}\n".to_utf8()) == Ok([Ok("a\nb"), Err("missing")])
expect decode("{}".to_utf8()) == Ok([])
expect {
	prefix = "{\"v\":1,\"ok\":true,\"text\":\"saved\"}\n".to_utf8()
	decode(prefix.concat([123, 34, 0xe9])) == Ok([Ok("saved")])
}
expect decode("{}\npartial".to_utf8()) == Err("Invalid journal line")
expect decode([0xe9, 10]) == Err("Invalid UTF-8 in journal")
expect {
	[
		"{\"v\":1,\"ok\":true,\"text\":\"a\"}\n\n",
		"{\"v\":1,\"ok\":true,\"text\":\"a\"}junk\n",
		"{\"v\":2,\"ok\":true,\"text\":\"a\"}\n",
	].all(|history| decode(history.to_utf8()) == Err("Invalid journal line"))
}
expect ReplHistory.line_bytes(Err("雪\n")) == "{\"v\":1,\"ok\":false,\"text\":\"雪\\n\"}\n".to_utf8().len().to_i64_wrap()
