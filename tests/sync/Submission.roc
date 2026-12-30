import events.SessionEvent
import http.HttpClient
import Replay
import server.Feed
import server.StoredEvent
import server.Submit

Submission := []

worker = "00000000-0000-4000-8000-000000000001"

other_worker = "00000000-0000-4000-8000-000000000002"

routed_key = "01234567-89ab-4cde-8f01-23456789abcd"

direct_key = "01234567-89ab-4cde-8f01-23456789abce"

default_key = "00000000-0000-4000-8000-000000000099"

direct = { message: "hello worker", session_id: Some(worker), client_message_id: Some(direct_key) }

Request : { id : U64, path : Str, body : Str }

emit : HttpClient, HttpClient.Submission -> Try((HttpClient, Request), Str)
emit = |state, submission| match HttpClient.update(state, Send(submission)) {
	(sending, Post(id, path, body)) if path == "/message" => Ok((sending, { id, path, body }))
	(_, effect) => Err("Expected POST /message, got ${Str.inspect(effect)}")
}

Fixture : { first_id : I64, live_worker : HttpClient.Optional(Str), prior : Dict(Str, Submit.PriorRow), enqueue_result : Submit.Result }

Exchange : { response : Submit.Response, append_attempts : List(Feed.EventRow) }

row : I64, SessionEvent.Event -> Feed.EventRow
row = |event_id, event| {
	event_key = match StoredEvent.supplied_key(event) {
		Some(key) => key
		None => default_key
	}
	{ event_id, event_key, created_at: "stamp", version: SessionEvent.version, data: SessionEvent.encode(event) }
}

# This fixture observes only the pure plan, status and attempted writes with scripted inputs.
# IDs and the SQLite default key are scripted. This does not exercise SQL lookup, transactions,
# worker liveness or ordering, database uniqueness, or durability.
record : Fixture, Submit.Submission, HttpClient.Optional(Submit.PriorRow) -> (Try(Submit.RecordResult, [DecodeFailed(Str), UnknownEvent(Str), NotFound, EmptyInstruction]), List(Feed.EventRow))
record = |fixture, message, prior| match Submit.plan("router", message, prior) {
	Ok(Routed(target, event)) => (Ok(Recorded(target)), [row(fixture.first_id, event)])
	Ok(Direct(target, event, linked)) => {
		first = row(fixture.first_id, event)
		instruction = linked(first.event_id)
		match StoredEvent.worker_for(instruction) {
			Ok(Some(id)) if fixture.live_worker != Some(id) => (Err(NotFound), [first])
			Ok(_) => (Ok(Recorded(target)), [first, row(first.event_id + 3, instruction)])
			Err(error) => (Err(error), [first])
		}
	}
	Ok(Duplicate(target)) => (Ok(Duplicate(target)), [])
	Ok(Conflict) => (Ok(Conflict), [])
	Err(error) => (Err(error), [])
}

respond : Fixture, Str -> Exchange
respond = |fixture, body| match Submit.decode_message(body) {
	Err(InvalidMessage) => { response: Submit.invalid_message, append_attempts: [] }
	Ok(message) => match Submit.delivery(message) {
		Enqueue => { response: Submit.response(fixture.enqueue_result), append_attempts: [] }
		Await(key) => {
			prior = match fixture.prior.get(key) {
				Ok(found) => Some(found)
				Err(_) => None
			}
			(result, append_attempts) = record(fixture, message, prior)
			response = Submit.response(Submit.receipt(result, Str.inspect))
			{ response, append_attempts }
		}
	}
}

receive : HttpClient, Request, Submit.Response -> (HttpClient, HttpClient.Effect)
receive = |state, request, response| HttpClient.update(state, HttpResult(request.id, Response({ status: response.status, body: response.body.to_utf8() })))

replayed : HttpClient, List(Feed.EventRow) -> Try(HttpClient.Page, Str)
replayed = |state, rows| {
	(fetching, get) = HttpClient.update(state, Sync)
	exchange = Replay.get(rows, get).map_err(Str.inspect)?
	(applying, effect) = HttpClient.update(fetching, exchange.action)
	match effect {
		Apply(id, page) if id == exchange.id and !page.has_more => {
			(committed, ack) = HttpClient.update(applying, ApplyResult(id, True))
			if ack != Synced(page.cursor) or HttpClient.cursor(committed) != page.cursor {
				return Err("POST replay did not commit: ${Str.inspect(ack)}")
			}
			Ok(page)
		}
		_ => Err("Expected a single POST replay page, got ${Str.inspect(effect)}")
	}
}

routed_fixture : Fixture
routed_fixture = { first_id: 9007199254740993, live_worker: None, prior: Dict.empty(), enqueue_result: Ok({}) }

direct_fixture : Fixture
direct_fixture = { first_id: 9007199254740996, live_worker: Some(worker), prior: Dict.empty(), enqueue_result: Ok({}) }

routed_trace : List(HttpClient.Change)
routed_trace = [
	{ event_id: 9007199254740993, session_id: "router", kind: User({ content: "hello router", destination_session_id: None, client_message_id: Some(routed_key) }) },
]

direct_trace : List(HttpClient.Change)
direct_trace = [
	{ event_id: 9007199254740996, session_id: "router", kind: User({ content: "hello worker", destination_session_id: Some(worker), client_message_id: Some(direct_key) }) },
	{ event_id: 9007199254740999, session_id: worker, kind: Instruction({ content: "hello worker", source_event_id: 9007199254740996, client_message_id: Some(direct_key) }) },
]

send_and_replay : Fixture, HttpClient.Submission -> Try((U16, HttpClient.Effect, HttpClient.Page), Str)
send_and_replay = |fixture, submission| {
	(sending, request) = emit(HttpClient.init(0), submission)?
	exchange = respond(fixture, request.body)
	(sent, effect) = receive(sending, request, exchange.response)
	if exchange.response.status != 200 {
		return Err("Cannot replay failed POST: ${Str.inspect(exchange.response)}")
	}
	page = replayed(sent, exchange.append_attempts)?
	Ok((exchange.response.status, effect, page))
}

expect {
	result = send_and_replay(routed_fixture, { message: "hello router", session_id: Some("router"), client_message_id: Some(routed_key.with_ascii_uppercased()) })
	entries = [{ event_id: 9007199254740993, event_key: Some(routed_key), created_at: Some("stamp"), version: 1, event: UserReceived({ session_id: "router", content: "hello router", client_message_id: Some(routed_key) }) }]
	result == Ok((200, Sent, { cursor: 9007199254740993, has_more: False, changes: routed_trace, events: entries }))
}

expect {
	result = send_and_replay(direct_fixture, direct)
	entries = [
		{ event_id: 9007199254740996, event_key: Some(direct_key), created_at: Some("stamp"), version: 1, event: DirectSubmitted({ session_id: "router", to: worker, content: "hello worker", client_message_id: Some(direct_key) }) },
		{ event_id: 9007199254740999, event_key: Some("00000000-0000-4000-8000-000000000099"), created_at: Some("stamp"), version: 1, event: InstructionReceived({ session_id: worker, source: 9007199254740996, content: "hello worker", client_message_id: Some(direct_key) }) },
	]
	result == Ok((200, Sent, { cursor: 9007199254740999, has_more: False, changes: direct_trace, events: entries }))
}

check_reply : HttpClient, Fixture, HttpClient.Submission, U16, Str, HttpClient.Effect -> Try({}, Str)
check_reply = |state, fixture, submission, status, body, expected| {
	(sending, request) = emit(state, submission)?
	exchange = respond(fixture, request.body)
	(done, effect) = receive(sending, request, exchange.response)
	if exchange.response.status == status and exchange.response.body == body and effect == expected and exchange.append_attempts.is_empty() and HttpClient.cursor(done) == HttpClient.cursor(state) {
		Ok({})
	} else {
		Err("Expected ${status.to_str()} with ${Str.inspect(body)} and no append attempts, got ${Str.inspect(exchange)} and ${Str.inspect(effect)}")
	}
}

retry_after_delete : {} -> Try({}, Str)
retry_after_delete = |_| {
	(sending, first) = emit(HttpClient.init(0), direct)?
	recorded = respond(direct_fixture, first.body)
	source = match recorded.append_attempts {
		[first_row, _] if recorded.response.status == 200 => first_row
		_ => return Err("Expected direct to record a pair before the reply was lost: ${Str.inspect(recorded)}")
	}
	(lost, failure) = HttpClient.update(sending, HttpResult(first.id, TransportFailure))
	if failure != Failed(TransportFailure) or HttpClient.cursor(lost) != 0 {
		return Err("Expected transport failure without automatic resend: ${Str.inspect(failure)}")
	}
	(retrying, retry) = emit(lost, direct)?
	if retry.id == first.id or retry.path != first.path or retry.body != first.body {
		return Err("Explicit retry changed the path/body or reused the request ID")
	}
	prior = { event_id: source.event_id, version: source.version, data: source.data }
	deleted = { ..direct_fixture, live_worker: None, prior: Dict.single(direct_key, prior) }
	exchange = respond(deleted, retry.body)
	(sent, effect) = receive(retrying, retry, exchange.response)
	if exchange.response.status != 200 or effect != Sent or !exchange.append_attempts.is_empty() or HttpClient.cursor(sent) != 0 {
		return Err("Expected exact retry after deletion to succeed without append: ${Str.inspect(exchange)}")
	}
	conflict_body = "client_message_id already used for a different submission"
	check_reply(sent, deleted, { ..direct, message: "changed content" }, 409, conflict_body, Failed(HttpStatus(409)))?
	check_reply(sent, deleted, { ..direct, session_id: Some(other_worker) }, 409, conflict_body, Failed(HttpStatus(409))).map_err(|err| "Changed destination: ${err}")?
	Ok({})
}

retry_result = retry_after_delete({})
expect retry_result == Ok({})

missing_live_worker = emit(HttpClient.init(0), { ..direct, client_message_id: Some(routed_key) }).map_ok(
	|(sending, request)| {
		exchange = respond({ ..direct_fixture, live_worker: None }, request.body)
		(_, effect) = receive(sending, request, exchange.response)
		(exchange.response.status, effect)
	},
)
expect missing_live_worker == Ok((404, Failed(HttpStatus(404))))

malformed_target = check_reply(HttpClient.init(0), direct_fixture, { ..direct, session_id: Some("not-a-uuid") }, 404, "Session not found", Failed(HttpStatus(404)))
expect malformed_target == Ok({})

wrong_field_type = respond(direct_fixture, "{\"message\":\"hello worker\",\"session_id\":42,\"client_message_id\":\"01234567-89ab-4cde-8f01-23456789abce\"}")
expect wrong_field_type.response.status == 400 and wrong_field_type.append_attempts.is_empty()

bad_prior = {
	prior = {
		event_id: 9007199254740993,
		version: 2,
		data: "{\"kind\":\"DirectSubmitted\",\"payload\":{\"session_id\":\"router\",\"to\":\"00000000-0000-4000-8000-000000000001\",\"content\":\"hello worker\",\"client_message_id\":\"01234567-89ab-4cde-8f01-23456789abce\"}}",
	}
	check_reply(HttpClient.init(0), { ..direct_fixture, prior: Dict.single(direct_key, prior) }, direct, 500, "Could not record submission", Failed(HttpStatus(500)))
}
expect bad_prior == Ok({})

# The outcome of enqueueing, not the missing worker, determines the unkeyed reply.
unkeyed = { ..direct, client_message_id: None }

missing_worker = { ..direct_fixture, live_worker: None }

unkeyed_enqueue = check_reply(HttpClient.init(0), missing_worker, unkeyed, 200, "", Sent)
expect unkeyed_enqueue == Ok({})
unkeyed_closed = check_reply(HttpClient.init(0), { ..missing_worker, enqueue_result: Err(Closed) }, unkeyed, 503, "Application stopped", Failed(HttpStatus(503)))
expect unkeyed_closed == Ok({})
