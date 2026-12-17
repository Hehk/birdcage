Value := [Text(Str), Number(U64), Flag(Bool), Seq(List(Value)), Map(List((Str, Value)))].{
	# Without a Bool annotation, Roc can infer True and False as tags and encode them as strings.
	from : a -> Value where [a.encoder_for : Format -> (a, Value -> Try(Value, []))]
	from = |value| {
		Shape : a
		encode = Shape.encoder_for(Format.Default)
		Ok(result) = encode(value, Map([]))
		result
	}

	Format := [Default].{
		rename_field = |_, name| name
		encode_str = |s, _| Ok(Text(s))
		encode_bool = |b, _| Ok(Flag(b))
		encode_u64 = |n, _| Ok(Number(n))

		encode_record = |state, _, write_fields| {
			fields = write_fields([], |acc, name, write| Ok(acc.append((name, write(state)?))))?
			Ok(Map(fields))
		}

		encode_list = |state, _, write_items| {
			items = write_items([], |acc, write| Ok(acc.append(write(state)?)))?
			Ok(Seq(items))
		}

		encode_tag = |state, tag, count, write_items| {
			name = tag.with_ascii_lowercased()
			if count == 0 {
				Ok(Text(name))
			} else {
				Ok(Map([(name, encode_list(state, count, write_items)?)]))
			}
		}
	}
}
