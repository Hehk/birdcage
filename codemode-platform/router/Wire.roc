Wire := [].{
	Reply : Try(Str, [ToolFailure(Str)])
	sessions_list! : () => Reply
	sessions_search! : Str => Reply
	sessions_read! : Str, U32, U32 => Reply
	create_session! : Str => Reply
	send_to_session! : Str, Str => Reply

	# Hosted unions have fixed layouts. Decode into Roc values so ? can combine tool errors.
	decode = |ToolFailure(json)| match Json.parse(json) {
		Ok(error) => error
		Err(_) => crash "Invalid tool error"
	}
}
