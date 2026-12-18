import Conversation

SessionEvent := [].{
	Option(a) : [None, Some(a)]
	Fact : [
		SessionCreated({ kind : [Router, Worker], title : Option(Str) }),
		InitialMetadata({ title : Str, summary : Str }),
		SessionRenamed(Option(Str)),
		SessionDeleted,
		UserReceived(Str),
		ReportReceived({ session_id : Str, summary : Str }),
		DirectSubmitted({ to : Str, content : Str }),
		InstructionReceived({ source : I64, content : Str }),
		TurnStarted(I64),
		TurnAdvanced({ turn : I64, parent : I64, step : Step }),
	]
	Step : [
		Assistant(Str, Conversation.Phase),
		Reasoning(Str),
		ToolCalled(Conversation.ToolCall),
		ToolReturned({ call_event_id : I64, output : Str }),
		Succeeded(I64),
		Failed({ input : I64, detail : Str }),
	]
	Record : { session : Str, fact : Fact }

	encode : Record -> Str
	encode = |{ session, fact }| Json.to_str({ version: 1.U64, session, fact })

	decode : Str -> Try(Record, [Malformed, UnsupportedVersion(U64)])
	decode = |data| {
		# A newer version may contain facts this decoder has never seen.
		header : Try({ version : U64 }, _)
		header = Json.parse(data)
		{ version } = header.map_err(|_| Malformed)?
		if version != 1 {
			return Err(UnsupportedVersion(version))
		}
		Json.parse(data).map_err(|_| Malformed)
	}

	report_text : { session_id : Str, summary : Str } -> Str
	report_text = |report| Json.to_str(report)
}

expect {
	facts : List(SessionEvent.Fact)
	facts = [
		SessionCreated({ kind: Router, title: Some("Router") }),
		SessionCreated({ kind: Worker, title: None }),
		InitialMetadata({ title: "Goal", summary: "Plan" }),
		SessionRenamed(Some("New title")),
		SessionRenamed(None),
		SessionDeleted,
		UserReceived("💬\n\"abc\""),
		ReportReceived({ session_id: "worker", summary: "done" }),
		DirectSubmitted({ to: "worker", content: "hello" }),
		InstructionReceived({ source: 9007199254740993, content: "hello" }),
		TurnStarted(9007199254740993),
	].concat(
		[
			Assistant("checking", Commentary),
			Assistant("done", FinalAnswer),
			Assistant("ok", Unspecified),
			Reasoning("{opaque}"),
			ToolCalled({ call_id: "abc", tool: Repl({ source: "💬\n\"abc\"" }) }),
			ToolReturned({ call_event_id: 40, output: "" }),
			Succeeded(10),
			Failed({ input: 10, detail: "offline" }),
		].map(|step| TurnAdvanced({ turn: 20, parent: 30, step })),
	)
	facts.all(
		|fact| {
			record = { session: "session", fact }
			SessionEvent.decode(SessionEvent.encode(record)) == Ok(record)
		},
	)
}

expect {
	data =
		\\{"version":1,"session":"worker","fact":{"TurnAdvanced":{"turn":9007199254740993,"parent":9007199254741000,"step":{"Assistant":["done","FinalAnswer"]}}}}
	SessionEvent.decode(data) == Ok({ session: "worker", fact: TurnAdvanced({ turn: 9007199254740993, parent: 9007199254741000, step: Assistant("done", FinalAnswer) }) })
}

expect {
	SessionEvent.decode("{\"version\":2,\"session\":\"router\",\"fact\":\"future\"}") == Err(UnsupportedVersion(2)) and
		SessionEvent.decode("{\"version\":1,\"session\":\"router\"}") == Err(Malformed) and
			SessionEvent.decode("{\"session\":\"router\"}") == Err(Malformed)
}
