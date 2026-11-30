import pf.File

Edit := [].{
	Args : { path : Str, oldText : Str, newText : Str }
	Error : [EmptyOldText, NoMatch, MultipleMatches, ReadFailed(File.Error), WriteFailed(File.Error)]

	run! : Str, Args => Try({}, Error)
	run! = |workspace, { path, oldText, newText }| {
		contents = File.read_beneath!(workspace, path).map_err(|error| ReadFailed(error))?
		updated = replace_unique(contents, oldText, newText)?
		File.write_beneath!(workspace, path, updated).map_err(|error| WriteFailed(error))
	}
}

replace_unique : Str, Str, Str -> Try(Str, [EmptyOldText, NoMatch, MultipleMatches])
replace_unique = |contents, old, new| {
	if old.is_empty() {
		return Err(EmptyOldText)
	}
	match contents.split_on(old) {
		[before, after] => {
			if has_overlapping_match(old, after) {
				Err(MultipleMatches)
			} else {
				Ok(before.concat(new).concat(after))
			}
		}
		[_] => Err(NoMatch)
		_ => Err(MultipleMatches)
	}
}

has_overlapping_match : Str, Str -> Bool
has_overlapping_match = |old, after| {
	bytes = old.to_utf8()
	lead = bytes.get(0) ?? 0
	width = if lead < 0x80 {
		1
	} else if lead < 0xe0 {
		2
	} else if lead < 0xf0 {
		3
	} else {
		4
	}
	suffix = Str.from_utf8(bytes.drop_first(width)) ?? ""
	suffix.concat(after).contains(old)
}

expect replace_unique("before\n雪\nafter", "雪", "rain") == Ok("before\nrain\nafter")
expect replace_unique("abc", "b", "") == Ok("ac")
expect replace_unique("abc", "", "x") == Err(EmptyOldText)
expect replace_unique("abc", "missing", "x") == Err(NoMatch)
expect replace_unique("abc abc", "abc", "x") == Err(MultipleMatches)
expect replace_unique("雪雪雪", "雪雪", "x") == Err(MultipleMatches)
