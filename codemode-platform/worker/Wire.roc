Wire := [].{
	Reply : Try(Str, [ToolFailure(Str)])
	read! : Str => Reply
	write! : Str, Str => Reply
	edit! : Str, Str, Str => Reply
	send_summary! : Str => Reply
	bash! : Str => Reply

	# Hosted unions have fixed layouts. Decode into Roc values so ? can combine tool errors.
	decode = |ToolFailure(json)| match Json.parse(json) {
		Ok(error) => error
		Err(_) => crash "Invalid tool error"
	}
}
