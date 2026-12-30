import events.SessionEvent
import uuid.Uuid
import StoredEvent

Submit := [].{
	Submission : { content : Str, to : SessionEvent.Option(Str), client_message_id : SessionEvent.Option(Str) }
	PriorRow : { event_id : I64, version : I64, data : Str }
	RecordResult : [Recorded(Str), Duplicate(Str), Conflict]
	Plan : [Routed(Str, SessionEvent.Event), Direct(Str, SessionEvent.Event, I64 -> SessionEvent.Event), Duplicate(Str), Conflict]
	Result : Try({}, [Closed, Conflict, UnknownSession, EmptyInstruction, SubmissionFailed(Str)])
	Response : { status : U16, body : Str, content_type : Str }

	decode_message : Str -> Try(Submission, [InvalidMessage])
	decode_message = |body| {
		parsed : Try({ message : Str, session_id ?: Str, client_message_id ?: Str }, _)
		parsed = Json.parse(body)
		request = parsed.map_err(|_| InvalidMessage)?
		to = match request.?session_id {
			Ok(id) => Some(id)
			Err(_) => None
		}
		client_message_id = match request.?client_message_id {
			Ok(id) => Some(Uuid.canonical(id).map_err(|_| InvalidMessage)?)
			Err(_) => None
		}
		Ok({ content: request.message, to, client_message_id })
	}

	delivery : Submission -> [Enqueue, Await(Str)]
	delivery = |submission| match submission.client_message_id {
		None => Enqueue
		Some(id) => Await(id)
	}

	plan : Str, Submission, SessionEvent.Option(PriorRow) -> Try(Plan, [DecodeFailed(Str), UnknownEvent(Str), NotFound])
	plan = |router, { to, content, client_message_id }, previous| {
		event : SessionEvent.Event
		event = match to {
			None => UserReceived({ session_id: router, content, client_message_id })
			Some(session) => DirectSubmitted({ session_id: router, to: session, content, client_message_id })
		}
		session = match to {
			None => router
			Some(id) => id
		}
		match previous {
			Some(row) if matches_prior(StoredEvent.decode(row.event_id, row.version, row.data)?, event) => Ok(Duplicate(session))
			Some(_) => Ok(Conflict)
			None => match to {
				None => Ok(Routed(router, event))
				Some(id) if Uuid.is_canonical(id) =>
					Ok(Direct(id, event, |source| InstructionReceived({ session_id: id, source, content, client_message_id })))
				Some(_) => Err(NotFound)
			}
		}
	}

	receipt : Try(RecordResult, _), (_ -> Str) -> Result
	receipt = |result, error_message| match result {
		Ok(Conflict) => Err(Conflict)
		Ok(_) => Ok({})
		Err(NotFound) => Err(UnknownSession)
		Err(EmptyInstruction) => Err(EmptyInstruction)
		Err(error) => Err(SubmissionFailed(error_message(error)))
	}

	invalid_message : Response
	invalid_message = plain(400, "Expected a message string, optional session_id string and optional client_message_id UUID")

	response : Result -> Response
	response = |result| match result {
		Ok({}) => plain(200, "")
		Err(Closed) => plain(503, "Application stopped")
		Err(Conflict) => plain(409, "client_message_id already used for a different submission")
		Err(UnknownSession) => plain(404, "Session not found")
		Err(EmptyInstruction) => plain(400, "Expected a nonempty instruction")
		Err(SubmissionFailed(_)) => plain(500, "Could not record submission")
	}
}

# Legacy rows can carry uppercase UUIDs even when the lookup key is canonical.
matches_prior : SessionEvent.Event, SessionEvent.Event -> Bool
matches_prior = |prior, event| match prior {
	UserReceived({ session_id, content, client_message_id: Some(id) }) =>
		event == UserReceived({ session_id, content, client_message_id: Some(id.with_ascii_lowercased()) })
	DirectSubmitted({ session_id, to, content, client_message_id: Some(id) }) =>
		event == DirectSubmitted({ session_id, to, content, client_message_id: Some(id.with_ascii_lowercased()) })
	_ => False
}

plain : U16, Str -> Submit.Response
plain = |status, body| { status, body, content_type: "text/plain; charset=utf-8" }

expect Submit.decode_message("{\"message\":\"hello\"}") == Ok({ content: "hello", to: None, client_message_id: None })
expect Submit.decode_message("{\"message\":\"hello\",\"session_id\":\"abc\"}") == Ok({ content: "hello", to: Some("abc"), client_message_id: None })
expect Submit.decode_message("{\"message\":\"hello\",\"session_id\":42}") == Err(InvalidMessage)

expect {
	id = "01234567-89ab-cdef-0123-456789abcdef"
	Submit.decode_message("{\"message\":\"hello\",\"client_message_id\":\"${id}\"}") == Ok({ content: "hello", to: None, client_message_id: Some(id) }) and
		Submit.decode_message("{\"message\":\"hello\",\"session_id\":\"abc\",\"client_message_id\":\"01234567-89AB-cDeF-0123-456789ABCDEF\"}") == Ok({ content: "hello", to: Some("abc"), client_message_id: Some(id) })
}

expect {
	["null", "42", "false", "[]", "{}"].concat(
		[
			"",
			"0123456789abcdef0123456789abcdef",
			"01234567-89ab-cdef-0123-456789abcdeg",
			"01234567-89a-bcdef-0123-456789abcdef",
			" 01234567-89ab-cdef-0123-456789abcdef",
		].map(Json.to_str),
	).all(|id| Submit.decode_message("{\"message\":\"hello\",\"client_message_id\":${id}}") == Err(InvalidMessage))
}

expect {
	worker = "00000000-0000-4000-8000-000000000001"
	id = "01234567-89ab-4cde-8f01-23456789abcd"
	direct = { content: "hello", to: Some(worker), client_message_id: Some(id) }
	match Submit.plan("router", direct, None) {
		Ok(Direct(session, event, instruction)) => {
			stored = Some({ event_id: 3, version: SessionEvent.version, data: SessionEvent.encode(event) })
			retry = |submission| Submit.plan("router", submission, stored)
			linked = instruction(3)
			session == worker and
				event == DirectSubmitted({ session_id: "router", to: worker, content: "hello", client_message_id: Some(id) }) and
					linked == InstructionReceived({ session_id: worker, source: 3, content: "hello", client_message_id: Some(id) }) and
						StoredEvent.worker_for(linked) == Ok(Some(worker)) and
							(
								match retry(direct) {
									Ok(Duplicate(target)) => target == worker
									_ => False
								}
							) and
								[{ ..direct, content: "changed" }, { ..direct, to: None }, { ..direct, to: Some("other") }].all(
									|changed| match retry(changed) {
										Ok(Conflict) => True
										_ => False
									},
								)
		}
		_ => False
	}
}

expect {
	routed = { content: "hello", to: None, client_message_id: Some("01234567-89ab-4cde-8f01-23456789abcd") }
	event : SessionEvent.Event
	event = UserReceived({ session_id: "router", content: routed.content, client_message_id: routed.client_message_id })
	stored = Some({ event_id: 3, version: SessionEvent.version, data: SessionEvent.encode(event) })
	match Submit.plan("router", routed, stored) {
		Ok(Duplicate("router")) => True
		_ => False
	}
}

expect {
	key = "01234567-89ab-4cde-8f01-23456789abcd"
	worker = "00000000-0000-4000-8000-000000000001"
	routed = { content: "hello", to: None, client_message_id: Some(key) }
	direct = { ..routed, to: Some(worker) }
	legacy = Some(key.with_ascii_uppercased())
	user = stored_row(UserReceived({ session_id: "router", content: "hello", client_message_id: legacy }))
	sent = stored_row(DirectSubmitted({ session_id: "router", to: worker, content: "hello", client_message_id: legacy }))
	duplicate = |submission, prior, session| match Submit.plan("router", submission, Some(prior)) {
		Ok(Duplicate(target)) => target == session
		_ => False
	}
	duplicate(routed, user, "router") and duplicate(direct, sent, worker) and
		conflicts("router", direct, user) and conflicts("router", routed, sent) and
			conflicts("router", { ..direct, content: "Hello" }, sent) and
				conflicts("router", { ..direct, to: Some("00000000-0000-4000-8000-000000000002") }, sent) and
					conflicts("Router", direct, sent)
}

expect {
	key = "01234567-89ab-4cde-8f01-23456789abcd"
	worker = "00000000-0000-4000-8000-000000000001"
	routed = { content: "hello", to: None, client_message_id: Some(key) }
	direct = { ..routed, to: Some(worker) }
	unkeyed = stored_row(UserReceived({ session_id: "router", content: "hello", client_message_id: None }))
	unkeyed_direct = stored_row(DirectSubmitted({ session_id: "router", to: worker, content: "hello", client_message_id: None }))
	instruction = stored_row(InstructionReceived({ session_id: worker, source: 2, content: "hello", client_message_id: Some(key) }))
	unrelated = stored_row(ReportReceived({ session_id: "router", worker_id: worker, summary: "hello" }))
	conflicts("router", routed, unkeyed) and conflicts("router", direct, unkeyed_direct) and
		conflicts("router", direct, instruction) and conflicts("router", routed, unrelated)
}

stored_row : SessionEvent.Event -> Submit.PriorRow
stored_row = |event| { event_id: 3, version: SessionEvent.version, data: SessionEvent.encode(event) }

conflicts : Str, Submit.Submission, Submit.PriorRow -> Bool
conflicts = |router, submission, row| match Submit.plan(router, submission, Some(row)) {
	Ok(Conflict) => True
	_ => False
}

expect {
	message = { content: "hello", to: None, client_message_id: None }
	id = "01234567-89ab-4cde-8f01-23456789abcd"
	Submit.delivery(message) == Enqueue and Submit.delivery({ ..message, client_message_id: Some(id) }) == Await(id)
}

expect {
	id = "01234567-89ab-4cde-8f01-23456789abcd"
	direct = { content: "hello", to: Some("bad-worker-id"), client_message_id: Some(id) }
	prior = { event_id: 262, version: 2, data: "{\"kind\":\"DirectSubmitted\",\"payload\":{\"session_id\":\"router\",\"to\":\"bad-worker-id\",\"content\":\"hello\",\"client_message_id\":\"${id}\"}}" }
	missing = match Submit.plan("router", direct, None) {
		Err(NotFound) => True
		_ => False
	}
	bad_prior = match Submit.plan("router", direct, Some(prior)) {
		Err(UnknownEvent("event 262 version 2")) => True
		_ => False
	}
	corrupt = match Submit.plan("router", direct, Some({ ..prior, version: 1, data: "{}" })) {
		Err(DecodeFailed("event 262 payload")) => True
		_ => False
	}
	missing and bad_prior and corrupt
}

expect {
	lookup_error = Submit.receipt(Err(NotFound), |_| "not found")
	storage_error = Submit.receipt(
		Err(UnknownEvent("event 262 version 2")),
		|error| match error {
			UnknownEvent(detail) => detail
			_ => "unexpected error"
		},
	)
	lookup_error == Err(UnknownSession) and storage_error == Err(SubmissionFailed("event 262 version 2")) and
		Submit.response(lookup_error) == { status: 404, body: "Session not found", content_type: "text/plain; charset=utf-8" } and
			Submit.response(storage_error) == { status: 500, body: "Could not record submission", content_type: "text/plain; charset=utf-8" }
}
