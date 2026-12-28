UuidFormat := [].{
	canonical : Str -> Try(Str, [InvalidUuid])
	canonical = |id| {
		lower = id.with_ascii_lowercased()
		if is_canonical(lower) {
			Ok(lower)
		} else {
			Err(InvalidUuid)
		}
	}

	is_canonical : Str -> Bool
	is_canonical = |id| {
		bytes = id.to_utf8()
		if bytes.len() != 36 {
			return False
		}
		var $index = 0
		for byte in bytes {
			valid = match $index {
				8 | 13 | 18 | 23 => byte == 45
				_ => (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)
			}
			if !valid {
				return False
			}
			$index = $index + 1
		}
		True
	}
}
