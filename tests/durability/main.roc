app [main!] { pf: platform "../../platform/webserver/main.roc" }

import Journal
import pf.Http
import pf.Sqlite
import pf.Stderr
import pf.Stdout
import pf.Task

Ledger : { acknowledged : List(Str), stored : Journal.Snapshot, router : Router }

Router : { title : Str, created_at : Str }

JsonText := { value : [Absent, Present(Str)] }.{
	parser_for = |encoding| |state| match Json.parse_null(encoding, state) {
		Ok(rest) => Ok({ value: JsonText.{ value: Absent }, rest })
		Err(_) => Json.parse_str(encoding, state).map_ok(|{ value, rest }| { value: JsonText.{ value: Present(value) }, rest })
	}
}

PublicSession : { id : Str, kind : Str, title : Str, created_at : Str, deleted_at : JsonText }

main! = |args| match args {
	[address, directory, prior, step] => match run!(address, directory, prior, step) {
		Ok(ledger) => {
			cut = if step != "x" and !ledger.acknowledged.is_empty() {
				"model"
			} else {
				"now"
			}
			Stdout.line!("${cut} ${Json.to_str(ledger)}")
			# Keep the writer lock until the supervisor has killed the server.
			if step == "x" {
				Task.sleep!(15000)
			}
			0
		}
		Err(Violation(detail)) => {
			Stdout.line!("Violation: ${detail}")
			1
		}
		Err(Fixture(detail)) => {
			Stderr.line!(detail)
			2
		}
	}
	_ => 2
}

run! : Str, Str, Str, Str => Try(Ledger, Journal.Failure)
run! = |address, directory, prior, step| {
	router = public_router!(address)?
	ledger : Ledger
	ledger = if prior.is_empty() {
		{ acknowledged: [], stored: Journal.empty, router }
	} else {
		Json.parse(prior).map_err(|_| Fixture("Invalid ledger"))?
	}
	if router != ledger.router {
		return Err(Violation("GET /sessions: router changed from ${Json.to_str(ledger.router)} to ${Json.to_str(router)}"))
	}
	count = match step {
		"x" | "1" => 1.U64
		"0" => 0
		"2" => 2
		"3" => 3
		_ => return Err(Fixture("Invalid step"))
	}
	db = Sqlite.open!("${directory}/birdcage/sessions/sessions.sqlite3").map_err(Journal.fixture)?
	stored = Journal.read!(db)?
	check_contents("recovered", ledger.acknowledged, contents(stored))?
	preserve(ledger.stored, stored)?

	locked = step == "x"
	if locked {
		Sqlite.begin_immediate!(db).map_err(Journal.fixture)?
	}
	acknowledged = submit!(address, ledger.acknowledged, count, locked)?
	if locked {
		return Ok({ acknowledged, stored, router })
	}
	next = if count == 0 and (acknowledged.is_empty() or stored.open_turn_id != 0) {
		stored
	} else {
		await_publication!(db, { acknowledged, stored, router })?
	}
	Sqlite.close!(db).map_err(Journal.fixture)?
	Ok({ acknowledged, stored: next, router })
}

submit! : Str, List(Str), U64, Bool => Try(List(Str), Journal.Failure)
submit! = |address, previous, count, locked| {
	var $accepted = previous
	while $accepted.len() < previous.len() + count {
		message = "message ${$accepted.len().to_str()}"
		response = request!(address, "POST", "/message", Json.to_str({ message: message }))?
		if response.status < 200 or response.status >= 300 {
			if locked and response.status >= 500 {
				break
			}
			return Err(Fixture("POST /message: ${response.status.to_str()} ${response_body(response)}"))
		}
		$accepted = $accepted.append(message)
	}
	Ok($accepted)
}

await_publication! : Sqlite.Connection, Ledger => Try(Journal.Snapshot, Journal.Failure)
await_publication! = |db, ledger| {
	# POST acknowledges the mailbox, not SQLite. Only a missing suffix or the initial TurnStarted may still arrive.
	var $tries = 0.U64
	while True {
		stored = Journal.read!(db)?
		preserve(ledger.stored, stored)?
		actual = contents(stored)
		if actual == ledger.acknowledged and stored.open_turn_id != 0 {
			return Ok(stored)
		}
		if $tries == 100 or actual != ledger.acknowledged.take_first(actual.len()) {
			check_contents("before cut", ledger.acknowledged, actual)?
			return Err(Violation("missing router TurnStarted for ${Json.to_str(stored.received.take_first(1))}"))
		}
		Task.sleep!(5)
		$tries = $tries + 1
	}
}

contents = |stored| stored.received.map(|receipt| receipt.content)

check_contents = |phase, expected, actual| if expected == actual {
	Ok({})
} else {
	Err(Violation("${phase} router UserReceived: expected ${Json.to_str(expected)}, got ${Json.to_str(actual)}"))
}

preserve = |previous, current| {
	if current.received.take_first(previous.received.len()) != previous.received {
		return Err(Violation("router UserReceived IDs/content changed: ${Json.to_str(previous.received)} -> ${Json.to_str(current.received)}"))
	}
	if previous.open_turn_id != 0 and current.open_turn_id != previous.open_turn_id {
		return Err(Violation("router open turn changed: ${previous.open_turn_id.to_str()} -> ${current.open_turn_id.to_str()} (0 means absent)"))
	}
	Ok({})
}

public_router! : Str => Try(Router, Journal.Failure)
public_router! = |address| {
	response = request!(address, "GET", "/sessions", "")?
	body = response_body(response)
	if response.status != 200 {
		return Err(Violation("GET /sessions: ${response.status.to_str()} ${Json.to_str(body)}"))
	}
	parsed : Try({ items : List(PublicSession) }, _)
	parsed = Json.parse(body)
	page = parsed.map_err(|_| Violation("invalid GET /sessions body: ${Json.to_str(body)}"))?
	match page.items {
		[{ id: "router", kind: "router", title, created_at, deleted_at: JsonText.{ value: Absent } }] => Ok({ title, created_at })
		_ => Err(Violation("GET /sessions: expected one live router, got ${Json.to_str(body)}"))
	}
}

response_body = |response| Str.from_utf8(response.body) ?? "Invalid UTF-8"

request! = |address, method, path, body| Http.send!({
	method,
	url: "http://${address}${path}",
	headers: [{ name: "Authorization", value: "Bearer fixture" }, { name: "Content-Type", value: "application/json" }],
	body: body.to_utf8(),
	timeout_ms: 4000,
}).map_err(|error| Fixture(Str.inspect(error)))
