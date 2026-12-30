app [main!] { events: "vendor/events/main.roc", http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst", pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import events.Sync
import http.Request
import pf.Http
import pf.Stdin
import pf.Stdout

base_id = 9007199254740992.I64

worker = "00000000-0000-4000-8000-000000000001"

routed_id = "01234567-89ab-4cde-8f01-23456789abcd"

direct_id = "01234567-89ab-4cde-8f01-23456789abce"

routed_text = "hello \"Birdcage\"\n💬"

direct_text = "hello worker"

pages : List(Sync.Page)
pages = [
	{
		cursor: base_id + 50,
		has_more: True,
		changes: [
			{ event_id: base_id + 1, session_id: "router", kind: Router(Some("Router")) },
			{ event_id: base_id + 2, session_id: "router", kind: User({ content: "seed", client_message_id: None, destination_session_id: None }) },
			{ event_id: base_id + 4, session_id: "router", kind: Assistant({ content: "ready 📚", phase: FinalAnswer }) },
		],
	},
	{ cursor: base_id + 100, has_more: True, changes: [] },
	{
		cursor: base_id + 103,
		has_more: False,
		changes: [
			{ event_id: base_id + 102, session_id: "router", kind: Rename(None) },
			{ event_id: base_id + 103, session_id: worker, kind: Worker(None) },
		],
	},
]

check = |ok, detail| if ok {
	Ok({})
} else {
	Err(CheckFailed(detail))
}

request = |host, method, path| {
	Request.from_method(method)
		.with_uri("${host.url}${path}")
		.add_header("Authorization", "Bearer ${host.token}")
}

response! = |req| {
	result = Http.send!(req, {})?
	Ok({ status: result.status(), body: result.body() })
}

fetch! = |host, state, effect| match effect {
	Some(Get(id, path)) => {
		result = response!(request(host, GET, path))?
		Ok((id, Sync.update(state, HttpResult(id, Response(result)))))
	}
	_ => Err(CheckFailed("expected GET"))
}

pull! = |host, initial| {
	var $step = Sync.update(initial, Sync)
	var $pages = []
	while True {
		(state, effect) = $step
		match effect {
			Some(Get(_, _)) => {
				(id, (received, next)) = fetch!(host, state, effect)?
				check(Sync.cursor(received) == Sync.cursor(state), "cursor advanced before apply ACK")?
				match next {
					Some(Apply(apply_id, page)) if apply_id == id => {
						$pages = $pages.append(page)
						(committed, after) = Sync.update(received, ApplyResult(id, True))
						check(Sync.cursor(committed) == page.cursor, "cursor did not advance on apply ACK")?
						$step = (committed, after)
					}
					_ => {
						$step = (received, next)
					}
				}
			}
			Some(Synced(cursor)) if cursor == Sync.cursor(state) => return Ok((cursor, $pages))
			_ => return Err(CheckFailed("expected GET or completion at the committed cursor"))
		}
	}
}

same_pages : List(Sync.Page), List(Sync.Page) -> Bool
same_pages = |actual, expected| actual == expected

submissions : List(Sync.Page) -> List(Sync.Change)
submissions = |replayed| {
	var $changes = []
	for page in replayed {
		for change in page.changes {
			match change.kind {
				User(_) | Instruction(_) => {
					$changes = $changes.append(change)
				}
				_ => {}
			}
		}
	}
	$changes
}

post! = |host, state, submission| match Sync.update(state, Send(submission)) {
	(sending, Some(Post(id, path, body))) => {
		req = request(host, POST, path).add_header("Content-Type", "application/json").with_body(body.to_utf8())
		result = response!(req)?
		Ok((sending, id, body, result))
	}
	_ => Err(CheckFailed("expected POST"))
}

send_retry! = |host, initial| {
	submission = { message: routed_text, session_id: None, client_message_id: Some(routed_id.with_ascii_uppercased()) }
	(sending, id, body, result) = post!(host, initial, submission)?
	check(result.status == 200, "first keyed send was not accepted")?
	# The server committed the POST, but pretend the consumer lost the response.
	(lost, failure) = Sync.update(sending, HttpResult(id, TransportFailure))
	match failure {
		Some(Failed(TransportFailure)) => {}
		_ => return Err(CheckFailed("ambiguous send should fail without retrying"))
	}

	(retrying, retry_id, retry_body, retry_result) = post!(host, lost, submission)?
	check(retry_id != id and retry_body == body, "explicit retry changed the submission or reused the request ID")?
	(sent, ack) = Sync.update(retrying, HttpResult(retry_id, Response(retry_result)))
	match ack {
		Some(Sent) => {}
		_ => return Err(CheckFailed("same-key retry was not accepted"))
	}

	(conflicting, conflict_id, _, conflict_result) = post!(host, sent, { ..submission, message: "changed" })?
	(done, conflict) = Sync.update(conflicting, HttpResult(conflict_id, Response(conflict_result)))
	match conflict {
		Some(Failed(HttpStatus(409))) => {}
		_ => return Err(CheckFailed("same-key changed content did not conflict"))
	}
	check(Sync.cursor(done) == Sync.cursor(initial), "send changed the sync cursor")
}

confirm_sends! = |host, cursor| {
	send_retry!(host, Sync.init(cursor))?
	(after_routed, routed) = pull!(host, Sync.init(cursor))?
	match submissions(routed) {
		[{ session_id: "router", kind: User({ content, client_message_id: Some(uuid), destination_session_id: None }), .. }] =>
			check(content == routed_text and uuid == routed_id, "routed send changed text or UUID")?
		_ => return Err(CheckFailed("expected exactly one routed User after retry and conflict"))
	}

	submission = { message: direct_text, session_id: Some(worker), client_message_id: Some(direct_id) }
	(sending, id, body, result) = post!(host, Sync.init(after_routed), submission)?
	sent = match Sync.update(sending, HttpResult(id, Response(result))) {
		(state, Some(Sent)) => state
		_ => return Err(CheckFailed("direct send was not accepted"))
	}
	(retrying, retry_id, retry_body, retry_result) = post!(host, sent, submission)?
	check(retry_id != id and retry_body == body, "direct retry changed the submission or reused the request ID")?
	match Sync.update(retrying, HttpResult(retry_id, Response(retry_result))) {
		(_, Some(Sent)) if retry_result.status == 200 => {}
		_ => return Err(CheckFailed("same-key direct retry did not return 200"))
	}
	(_, direct) = pull!(host, Sync.init(after_routed))?
	match submissions(direct) {
		[
			{ event_id, session_id: "router", kind: User(user) },
			{ session_id, kind: Instruction(instruction), .. },
		] => {
			check(user.content == direct_text and user.client_message_id == Some(direct_id) and user.destination_session_id == Some(worker), "direct User changed text, UUID or destination")?
			check(session_id == worker and instruction.content == direct_text and instruction.client_message_id == Some(direct_id) and instruction.source_event_id == event_id, "Instruction did not mirror and link to the direct User")
		}
		_ => Err(CheckFailed("expected one direct User and one worker Instruction after retry"))
	}
}

main! = |_args| {
	url = Stdin.line!()?
	token = Stdin.line!()?
	host = { url, token }
	(fetching, first) = Sync.update(Sync.init(0), Sync)
	(id, (applying, next)) = fetch!(host, fetching, first)?
	match next {
		Some(Apply(apply_id, _)) if apply_id == id => check(Sync.cursor(applying) == 0, "cursor advanced before apply ACK")?
		_ => return Err(CheckFailed("expected first apply"))
	}
	(initial, failed) = Sync.update(applying, ApplyResult(id, False))
	match failed {
		Some(Failed(ApplyFailure)) => check(Sync.cursor(initial) == 0, "failed apply advanced the cursor")?
		_ => return Err(CheckFailed("expected failed apply"))
	}

	(cursor, replayed) = pull!(host, initial)?
	check(same_pages(replayed, pages), "seeded pages or projections diverged")?
	(resumed, tail) = pull!(host, Sync.init(cursor))?
	check(resumed == cursor and tail.is_empty(), "saved cursor did not resume at the end")?
	confirm_sends!(host, cursor)?
	Stdout.line!("PASS: live pages, apply ACK, routed retry/conflict replay and linked direct retry replay")
}
