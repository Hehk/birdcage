import core.Core
import pf.HttpServer
import pf.Stderr
import uuid.Uuid

Messages := [].{
	submit! : Core.Inbox, HttpServer.Request => HttpServer.Response
	submit! = |inbox, request| {
		submission = match decode_message(request.body) {
			Ok(value) => value
			Err(InvalidMessage) => return HttpServer.plain(400, "Expected a message string, optional session_id string and optional client_message_id UUID")
		}
		result = Core.submit!(inbox, submission)
		match result {
			Err(SubmissionFailed(detail)) => Stderr.line!("Could not record submission: ${detail}")
			_ => {}
		}
		response(result)
	}
}

decode_message : Str -> Try(Core.Submission, [InvalidMessage])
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

response : Core.SubmissionResult -> HttpServer.Response
response = |result| match result {
	Ok({}) => HttpServer.plain(200, "")
	Err(Closed) => HttpServer.plain(503, "Application stopped")
	Err(Conflict) => HttpServer.plain(409, "client_message_id already used for a different submission")
	Err(UnknownSession) => HttpServer.plain(404, "Session not found")
	Err(EmptyInstruction) => HttpServer.plain(400, "Expected a nonempty instruction")
	Err(SubmissionFailed(_)) => HttpServer.plain(500, "Could not record submission")
}

expect {
	[
		decode_message("{\"message\":\"hello\"}") == Ok({ content: "hello", to: None, client_message_id: None }),
		decode_message("{\"message\":\"hello\",\"session_id\":\"abc\"}") == Ok({ content: "hello", to: Some("abc"), client_message_id: None }),
		decode_message("{\"message\":\"hello\",\"client_message_id\":\"01234567-89AB-cDeF-0123-456789ABCDEF\"}") == Ok({ content: "hello", to: None, client_message_id: Some("01234567-89ab-cdef-0123-456789abcdef") }),
	].all(|check| check)
}

expect {
	[
		"not JSON",
		"{}",
		"{\"message\":42}",
		"{\"message\":\"hello\",\"session_id\":42}",
		"{\"message\":\"hello\",\"client_message_id\":null}",
		"{\"message\":\"hello\",\"client_message_id\":\"01234567-89ab-cdef-0123-456789abcdeg\"}",
	].all(|body| decode_message(body) == Err(InvalidMessage))
}

expect {
	[
		response(Ok({})) == HttpServer.plain(200, ""),
		response(Err(Closed)) == HttpServer.plain(503, "Application stopped"),
		response(Err(Conflict)) == HttpServer.plain(409, "client_message_id already used for a different submission"),
		response(Err(UnknownSession)) == HttpServer.plain(404, "Session not found"),
		response(Err(EmptyInstruction)) == HttpServer.plain(400, "Expected a nonempty instruction"),
		response(Err(SubmissionFailed("private detail"))) == HttpServer.plain(500, "Could not record submission"),
	].all(|check| check)
}
