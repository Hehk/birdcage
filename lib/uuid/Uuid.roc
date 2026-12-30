Uuid := [].{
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

	format_v4 : List(U8) -> Try(Str, [InvalidEntropySize])
	format_v4 = |bytes| {
		if bytes.len() != 16 {
			return Err(InvalidEntropySize)
		}
		var $text = []
		var $index = 0
		for byte in bytes {
			if $index == 4 or $index == 6 or $index == 8 or $index == 10 {
				$text = $text.append(45)
			}
			value = match $index {
				6 => byte.bitwise_and(0x0f).bitwise_or(0x40)
				8 => byte.bitwise_and(0x3f).bitwise_or(0x80)
				_ => byte
			}
			$text = $text.append(hex_digit(value / 16)).append(hex_digit(value % 16))
			$index = $index + 1
		}
		Ok(Str.from_utf8_lossy($text))
	}
}

hex_digit : U8 -> U8
hex_digit = |nibble| if nibble < 10 {
	48 + nibble
} else {
	87 + nibble
}

expect Uuid.is_canonical("00000000-0000-4000-8000-000000000000") and !Uuid.is_canonical("00000000-0000-4000-8000-00000000000g") and !Uuid.is_canonical("unrelated")

expect Uuid.format_v4([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) == Ok("00000000-0000-4000-8000-000000000000")

expect Uuid.format_v4([0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0xff, 0xab, 0xff, 0xcd, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]) == Ok("91929394-9596-4fab-bfcd-aabbccddeeff")

expect {
	short = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
	long = short.append(0).append(0)
	Uuid.format_v4(short) == Err(InvalidEntropySize) and Uuid.format_v4(long) == Err(InvalidEntropySize)
}
