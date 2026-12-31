import events.SessionEvent

StoredEvent := [].{
	decode : I64, I64, Str -> Try(SessionEvent.Event, [DecodeFailed(Str), UnknownEvent(Str)])
	decode = |id, stored_version, data| SessionEvent.decode(stored_version, data).map_err(
		|error| match error {
			Malformed => DecodeFailed("event ${id.to_str()} payload")
			UnsupportedVersion(version) => UnknownEvent("event ${id.to_str()} version ${version.to_str()}")
		},
	)

	supplied_key : SessionEvent.Event -> SessionEvent.Option(Str)
	supplied_key = |event| match event {
		UserReceived({ client_message_id, .. }) | DirectSubmitted({ client_message_id, .. }) => client_message_id
		_ => None
	}

	worker_for : SessionEvent.Event -> Try(SessionEvent.Option(Str), [EmptyInstruction])
	worker_for = |event| match event {
		InstructionReceived({ content, .. }) | ReportReceived({ summary: content, .. }) if content.trim().is_empty() => Err(EmptyInstruction)
		InstructionReceived({ session_id, .. }) => Ok(Some(session_id))
		_ => Ok(None)
	}
}

expect {
	key = "01234567-89ab-4cde-8f01-23456789abcd"
	routed = |client_message_id| UserReceived({ session_id: "router", content: "go", client_message_id })
	direct = |client_message_id| DirectSubmitted({ session_id: "router", to: "worker", content: "go", client_message_id })
	instruction = InstructionReceived({ session_id: "worker", source: 3, content: "go", client_message_id: Some(key) })
	[
		StoredEvent.supplied_key(routed(Some(key))) == Some(key),
		StoredEvent.supplied_key(direct(Some(key))) == Some(key),
		StoredEvent.supplied_key(routed(None)) == None,
		StoredEvent.supplied_key(direct(None)) == None,
		StoredEvent.supplied_key(instruction) == None,
	].all(|check| check)
}

expect StoredEvent.decode(262, 2, "not JSON") == Err(UnknownEvent("event 262 version 2"))

expect {
	report = |summary| ReportReceived({ session_id: "router", worker_id: "worker", summary })
	StoredEvent.worker_for(report(" \t\n")) == Err(EmptyInstruction) and StoredEvent.worker_for(report("done")) == Ok(None)
}

expect {
	instruction = |content| InstructionReceived({ session_id: "worker", source: 3, content, client_message_id: None })
	StoredEvent.worker_for(instruction(" \t\n")) == Err(EmptyInstruction) and StoredEvent.worker_for(instruction("continue")) == Ok(Some("worker"))
}
