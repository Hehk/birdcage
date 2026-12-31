import events.SessionEvent
import uuid.Uuid
import StoredEvent

MessageDelivery := [].{
	Request : { content : Str, to : SessionEvent.Option(Str), client_message_id : SessionEvent.Option(Str) }
	PriorRow : { event_id : I64, version : I64, data : Str }
	RecordResult : [Recorded(Str), Duplicate(Str), Conflict]
	Plan : [Routed(Str, SessionEvent.Event), Direct(Str, SessionEvent.Event, I64 -> SessionEvent.Event), Duplicate(Str), Conflict]

	plan : Str, Request, SessionEvent.Option(PriorRow) -> Try(Plan, [DecodeFailed(Str), UnknownEvent(Str), NotFound])
	plan = |router, { to, content, client_message_id }, previous| {
		(session, event) = match to {
			None => (router, UserReceived({ session_id: router, content, client_message_id }))
			Some(id) => (id, DirectSubmitted({ session_id: router, to: id, content, client_message_id }))
		}
		match previous {
			Some(row) if StoredEvent.decode(row.event_id, row.version, row.data)? == event => Ok(Duplicate(session))
			Some(_) => Ok(Conflict)
			None => match to {
				None => Ok(Routed(router, event))
				Some(id) if Uuid.is_canonical(id) =>
					Ok(Direct(id, event, |source| InstructionReceived({ session_id: id, source, content, client_message_id })))
				Some(_) => Err(NotFound)
			}
		}
	}
}

worker = "00000000-0000-4000-8000-000000000001"

key = "01234567-89ab-4cde-8f01-23456789abcd"

routed : MessageDelivery.Request
routed = { content: "hello", to: None, client_message_id: Some(key) }

direct = { ..routed, to: Some(worker) }

user : SessionEvent.Event
user = UserReceived({ session_id: "router", content: "hello", client_message_id: Some(key) })

sent : SessionEvent.Event
sent = DirectSubmitted({ session_id: "router", to: worker, content: "hello", client_message_id: Some(key) })

prior : SessionEvent.Event -> MessageDelivery.PriorRow
prior = |event| { event_id: 3, version: SessionEvent.version, data: SessionEvent.encode(event) }

expect match MessageDelivery.plan("router", direct, None) {
	Ok(Direct(session, event, instruction)) =>
		session == worker and event == sent and
			instruction(3) == InstructionReceived({ session_id: worker, source: 3, content: "hello", client_message_id: Some(key) })
	_ => False
}

expect match MessageDelivery.plan("router", routed, None) {
	Ok(Routed("router", event)) => event == user
	_ => False
}

expect [(routed, user, "router"), (direct, sent, worker)].all(
	|(request, event, target)| match MessageDelivery.plan("router", request, Some(prior(event))) {
		Ok(Duplicate(session)) => session == target
		_ => False
	},
)

conflicts = |router, request, event| match MessageDelivery.plan(router, request, Some(prior(event))) {
	Ok(Conflict) => True
	_ => False
}

expect [
	conflicts("router", direct, user),
	conflicts("router", routed, sent),
	conflicts("router", { ..direct, content: "Hello" }, sent),
	conflicts("router", { ..direct, to: Some("00000000-0000-4000-8000-000000000002") }, sent),
	conflicts("Router", direct, sent),
	conflicts("router", routed, UserReceived({ session_id: "router", content: "hello", client_message_id: None })),
	conflicts("router", direct, DirectSubmitted({ session_id: "router", to: worker, content: "hello", client_message_id: None })),
	conflicts("router", direct, InstructionReceived({ session_id: worker, source: 2, content: "hello", client_message_id: Some(key) })),
	conflicts("router", routed, ReportReceived({ session_id: "router", worker_id: worker, summary: "hello" })),
].all(|check| check)

expect {
	invalid = { ..direct, to: Some("bad-worker-id") }
	row = { event_id: 262, version: 2, data: "{}" }
	missing = match MessageDelivery.plan("router", invalid, None) {
		Err(NotFound) => True
		_ => False
	}
	bad_version = match MessageDelivery.plan("router", invalid, Some(row)) {
		Err(UnknownEvent("event 262 version 2")) => True
		_ => False
	}
	bad_payload = match MessageDelivery.plan("router", invalid, Some({ ..row, version: 1 })) {
		Err(DecodeFailed("event 262 payload")) => True
		_ => False
	}
	missing and bad_version and bad_payload
}
