QueryParams := [].{
	parse : Str -> Try(Dict(Str, Str), [InvalidEncoding, DuplicateParameter])
	parse = |query| {
		var $params = Dict.empty()
		for param in query.split_on("&") {
			if !param.is_empty() {
				{ before, after } = param.split_first("=") ?? { before: param, after: "" }
				key = decode(before)?
				if $params.contains(key) {
					return Err(DuplicateParameter)
				}
				value = decode(after)?
				$params = $params.insert(key, value)
			}
		}
		Ok($params)
	}
}

decode : Str -> Try(Str, [InvalidEncoding])
decode = |text| {
	bytes = text.to_utf8()
	var $decoded = List.with_capacity(bytes.len())
	var $index = 0
	while $index < bytes.len() {
		byte = bytes.get($index).map_err(|_| InvalidEncoding)?
		$index = $index + 1
		match byte {
			0x25 => {
				high = hex(bytes.get($index).map_err(|_| InvalidEncoding)?)?
				low = hex(bytes.get($index + 1).map_err(|_| InvalidEncoding)?)?
				$decoded = $decoded.append(high * 16 + low)
				$index = $index + 2
			}
			0x2B => {
				$decoded = $decoded.append(0x20)
			}
			_ => {
				$decoded = $decoded.append(byte)
			}
		}
	}
	Str.from_utf8($decoded).map_err(|_| InvalidEncoding)
}

hex : U8 -> Try(U8, [InvalidEncoding])
hex = |byte| {
	if byte >= 0x30 and byte <= 0x39 {
		Ok(byte - 0x30)
	} else if byte >= 0x41 and byte <= 0x46 {
		Ok(byte - 0x41 + 10)
	} else if byte >= 0x61 and byte <= 0x66 {
		Ok(byte - 0x61 + 10)
	} else {
		Err(InvalidEncoding)
	}
}

expect QueryParams.parse("") == Ok(Dict.empty())
expect QueryParams.parse("q=one+two%2Bthree%26four%3d%C3%A9&flag&token=a=b") == Ok(
	Dict.empty().insert("q", "one two+three&four=é").insert("flag", "").insert("token", "a=b"),
)
expect QueryParams.parse("limit=1&l%69mit=2") == Err(DuplicateParameter)
expect QueryParams.parse("q=%") == Err(InvalidEncoding) and QueryParams.parse("q=%2x") == Err(InvalidEncoding) and QueryParams.parse("q=%FF") == Err(InvalidEncoding)
