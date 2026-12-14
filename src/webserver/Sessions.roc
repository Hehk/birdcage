import pf.HttpServer
import pf.Stderr
import core.Core

NullableText := [Missing, Text(Str)].{
	from_empty : Str -> NullableText
	from_empty = |value| if value.is_empty() {
		Missing
	} else {
		Text(value)
	}

	from_id : [Null, Value(I64)] -> NullableText
	from_id = |value| match value {
		Null => Missing
		Value(id) => Text(id.to_str())
	}

	from_text : [Null, Value(Str)] -> NullableText
	from_text = |value| match value {
		Null => Missing
		Value(text) => from_empty(text)
	}

	encoder_for = |encoding| |value, state| match value {
		Missing => Json.encode_null(encoding, state)
		Text(text) => Json.encode_str(encoding, text, state)
	}

	parser_for = |encoding| |state| match Json.parse_null(encoding, state) {
		Ok(rest) => Ok({ value: Missing, rest })
		Err(_) => Json.parse_str(encoding, state).map_ok(|{ value, rest }| { value: Text(value), rest })
	}
}

Sessions := [].{
	list! = |storage, request| {
		{ limit, cursor } = match pagination(request.query, 20) {
			Ok(value) => value
			Err(_) => return bad_page()
		}
		after = match list_cursor(cursor) {
			Ok(value) => value
			Err(_) => return bad_page()
		}
		match Core.list_sessions!(storage, after, limit + 1) {
			Ok(workers) => {
				rows = if cursor.is_empty() {
					[{ session: Core.router_session, activity: "" }].concat(workers)
				} else {
					workers
				}
				page = paginate(
					rows,
					limit,
					|{ session, activity }| if session.id == Core.router_session.id {
						Core.router_session.id
					} else {
						"${activity}.${session.id}"
					},
				)
				HttpServer.json(Json.to_str({ items: page.items.map(|row| session_json(row.session)), next_cursor: page.next_cursor }))
			}
			Err(error) => session_failure!(error)
		}
	}

	detail! = |storage, request, id| {
		{ limit, cursor } = match pagination(request.query, 50) {
			Ok(value) => value
			Err(_) => return bad_page()
		}
		after = match event_cursor(cursor) {
			Ok(value) => value
			Err(_) => return bad_page()
		}
		match Core.session_detail!(storage, id, after, limit + 1) {
			Ok({ session, events }) => {
				page = paginate(events, limit, |event| event.id.to_str())
				HttpServer.json(
					Json.to_str({
						session: session_json(session),
						events: { items: page.items.map(event_json), next_cursor: page.next_cursor },
					}),
				)
			}
			Err(error) => session_failure!(error)
		}
	}

	rename! = |storage, request, id| {
		title = match decode_title(request.body) {
			Ok(value) => value
			Err(_) => return HttpServer.plain(400, "Expected a title with non-whitespace text, or null to clear it")
		}
		match Core.rename_session!(storage, id, title) {
			Ok(session) => HttpServer.json(Json.to_str(session_json(session)))
			Err(error) => session_failure!(error)
		}
	}

	delete! = |storage, id| match Core.delete_session!(storage, id) {
		Ok({}) => HttpServer.plain(204, "")
		Err(error) => session_failure!(error)
	}
}

session_failure! : Core.SessionError => HttpServer.Response
session_failure! = |error| match error {
	UnknownSession => HttpServer.plain(404, "Session not found")
	ReadOnlySession => HttpServer.plain(405, "Router session is read-only")
	SessionStorageFailed(detail) => {
		Stderr.line!("Session request failed: ${detail}")
		HttpServer.plain(500, "Session request failed")
	}
}

session_json = |session| {
	id: session.id,
	kind: session.kind,
	title: NullableText.from_empty(session.title),
	auto_title: NullableText.from_empty(session.auto_title),
	summary: NullableText.from_empty(session.summary),
	created_at: NullableText.from_empty(session.created_at),
	updated_at: NullableText.from_empty(session.updated_at),
	deleted_at: NullableText.from_empty(session.deleted_at),
}

event_json = |event| {
	id: event.id.to_str(),
	kind: event.kind,
	content: match event.content {
		Null => ""
		Value(text) => text
	},
	parent_id: NullableText.from_id(event.parent_id),
	turn_id: NullableText.from_id(event.turn_id),
	source_chat_event_id: NullableText.from_id(event.source_chat_event_id),
	worker_outcome_event_id: NullableText.from_id(event.worker_outcome_event_id),
	tool: NullableText.from_text(event.tool),
	call_id: NullableText.from_text(event.call_id),
	tool_call_event_id: NullableText.from_id(event.tool_call_event_id),
	arguments: NullableText.from_text(event.arguments),
	created_at: event.created_at,
}

decode_title : Str -> Try(Str, [InvalidTitle])
decode_title = |body| {
	parsed : Try({ title : NullableText }, _)
	parsed = Json.parse(body)
	match parsed.map_err(|_| InvalidTitle)? {
		{ title: Missing } => Ok("")
		{ title: Text(value) } => {
			title = value.trim()
			if title.is_empty() {
				Err(InvalidTitle)
			} else {
				Ok(title)
			}
		}
	}
}

expect decode_title("{\"title\":\"  Review release  \"}") == Ok("Review release")
expect decode_title("{\"title\":null}") == Ok("")
expect decode_title("{\"title\":\" \\n \"}").is_err() and decode_title("{\"title\":7}").is_err() and decode_title("{}").is_err()

bad_page : () -> HttpServer.Response
bad_page = || HttpServer.plain(400, "Expected a limit from 1 to 100 and a valid cursor")

pagination : Dict(Str, Str), U64 -> Try({ limit : U64, cursor : Str }, [InvalidPage])
pagination = |query, default_limit| {
	for key in query.keys() {
		if key != "limit" and key != "cursor" {
			return Err(InvalidPage)
		}
	}
	limit = match query.get("limit") {
		Ok(value) => U64.from_str(value).map_err(|_| InvalidPage)?
		Err(_) => default_limit
	}
	cursor = match query.get("cursor") {
		Ok("") => return Err(InvalidPage)
		Ok(value) => value
		Err(_) => ""
	}
	if limit < 1 or limit > 100 {
		return Err(InvalidPage)
	}
	Ok({ limit, cursor })
}

expect pagination(Dict.empty(), 20) == Ok({ limit: 20, cursor: "" })
expect pagination(Dict.single("limit", "1").insert("cursor", "router"), 20) == Ok({ limit: 1, cursor: "router" })
expect pagination(Dict.single("limit", "0"), 20).is_err() and pagination(Dict.single("limit", "101"), 20).is_err()
expect pagination(Dict.single("cursor", ""), 20).is_err() and pagination(Dict.single("other", "1"), 20).is_err()

list_cursor : Str -> Try(Core.SessionCursor, [InvalidPage])
list_cursor = |cursor| {
	if cursor.is_empty() or cursor == Core.router_session.id {
		return Ok({ activity: "0", id: "" })
	}
	match cursor.split_on(".") {
		[activity, id] if !id.is_empty() => {
			value = I64.from_str(activity).map_err(|_| InvalidPage)?
			if value < 0 {
				return Err(InvalidPage)
			}
			Ok({ activity: value.to_str(), id })
		}
		_ => Err(InvalidPage)
	}
}

event_cursor : Str -> Try(I64, [InvalidPage])
event_cursor = |cursor| {
	if cursor.is_empty() {
		return Ok(0)
	}
	value = I64.from_str(cursor).map_err(|_| InvalidPage)?
	if value < 1 {
		Err(InvalidPage)
	} else {
		Ok(value)
	}
}

paginate : List(a), U64, (a -> Str) -> { items : List(a), next_cursor : NullableText }
paginate = |rows, limit, cursor_for| {
	if rows.len() <= limit {
		return { items: rows, next_cursor: Missing }
	}
	next_cursor = match rows.get(limit - 1) {
		Ok(last) => Text(cursor_for(last))
		Err(_) => Missing
	}
	{ items: rows.sublist({ start: 0, len: limit }), next_cursor }
}
