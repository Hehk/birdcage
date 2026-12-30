import events.SessionEvent

StoredEvent := [].{
	decode : I64, I64, Str -> Try(SessionEvent.Event, [DecodeFailed(Str), UnknownEvent(Str)])
	decode = |id, stored_version, data| SessionEvent.decode(stored_version, data).map_err(
		|error| match error {
			Malformed => DecodeFailed("event ${id.to_str()} payload")
			UnsupportedVersion(version) => UnknownEvent("event ${id.to_str()} version ${version.to_str()}")
		},
	)

	worker_for : SessionEvent.Event -> Try(SessionEvent.Option(Str), [EmptyInstruction])
	worker_for = |event| match event {
		InstructionReceived({ content, .. }) | ReportReceived({ summary: content, .. }) if content.trim().is_empty() => Err(EmptyInstruction)
		InstructionReceived({ session_id, .. }) => Ok(Some(session_id))
		_ => Ok(None)
	}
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
