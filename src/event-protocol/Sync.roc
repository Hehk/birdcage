import SessionEvent

Sync := {
	committed_cursor : I64,
	request_id : U64,
	phase : [Idle, Fetching(U64), Applying(U64, I64, Bool)],
}.{

	## Entries contain already-decoded events. A source may lack an event key or timestamp.
	Entry : { event_id : I64, event_key : SessionEvent.Option(Str), created_at : SessionEvent.Option(Str), version : I64, event : SessionEvent.Event }
	Batch : { events : List(Entry), has_more : Bool }
	Page : { cursor : I64, events : List(Entry), has_more : Bool }
	BatchResult : Try(Batch, [FetchFailure, InvalidBatch])
	Action : [Sync, BatchResult(U64, BatchResult), ApplyResult(U64, Bool)]
	Failure : [Busy, FetchFailure, InvalidBatch, ApplyFailure]
	Effect : [None, Fetch(U64, I64), Apply(U64, Page), Synced(I64), Failed(Failure)]

	## Use the stored cursor for this history, or zero for a fresh cache. Discard callbacks from before init.
	init : I64 -> Sync
	init = |committed_cursor| Sync.{ committed_cursor, request_id: 0, phase: Idle }

	cursor : Sync -> I64
	cursor = |state| state.committed_cursor

	## A source can check this before decoding a result.
	awaiting_batch : Sync, U64 -> Bool
	awaiting_batch = |state, id| match state.phase {
		Fetching(pending) => pending == id
		_ => False
	}

	## Commit the full page and proposed cursor atomically before acknowledging Apply.
	update : Sync, Action -> (Sync, Effect)
	update = |state, action| match action {
		Sync => match state.phase {
			Idle => fetch(state)
			_ => (state, Failed(Busy))
		}
		BatchResult(id, result) => if awaiting_batch(state, id) {
			receive({ ..state, phase: Idle }, id, result)
		} else {
			(state, None)
		}
		ApplyResult(id, success) => match state.phase {
			Applying(pending, proposed, has_more) if pending == id => {
				idle = { ..state, phase: Idle }
				if !success {
					return (idle, Failed(ApplyFailure))
				}
				committed = { ..idle, committed_cursor: proposed }
				if has_more {
					fetch(committed)
				} else {
					(committed, Synced(proposed))
				}
			}
			_ => (state, None)
		}
	}
}

fetch : Sync -> (Sync, Sync.Effect)
fetch = |state| {
	id = state.request_id + 1
	({ ..state, request_id: id, phase: Fetching(id) }, Fetch(id, state.committed_cursor))
}

receive : Sync, U64, Sync.BatchResult -> (Sync, Sync.Effect)
receive = |idle, id, result| match result {
	Err(FetchFailure) => (idle, Failed(FetchFailure))
	Err(InvalidBatch) => (idle, Failed(InvalidBatch))
	Ok({ events, has_more }) => {
		if events.is_empty() {
			if has_more {
				(idle, Failed(InvalidBatch))
			} else {
				(idle, Synced(idle.committed_cursor))
			}
		} else {
			var $cursor = idle.committed_cursor
			for entry in events {
				if entry.event_id <= 0 or entry.event_id <= $cursor or entry.version <= 0 {
					return (idle, Failed(InvalidBatch))
				}
				$cursor = entry.event_id
			}
			({ ..idle, phase: Applying(id, $cursor, has_more) }, Apply(id, { cursor: $cursor, events, has_more }))
		}
	}
}

fetch_info : Sync.Effect -> (U64, I64)
fetch_info = |effect| match effect {
	Fetch(id, after) => (id, after)
	_ => crash "expected Fetch"
}

expect {
	large = 9007199254740993.I64
	report = { event_id: 4, event_key: Some("00000000-0000-4000-8000-000000000004"), version: 1, created_at: Some("stamp"), event: ReportReceived({ session_id: "router", worker_id: "worker", summary: "summary" }) }
	started = { event_id: large, event_key: None, version: 1, created_at: None, event: TurnStarted({ session_id: "worker", input_id: 2 }) }
	batch : Sync.Batch
	batch = { events: [report, started], has_more: True }
	(fetching, first) = Sync.update(Sync.init(2), Sync)
	(id, after) = fetch_info(first)
	(busy, busy_fetch) = Sync.update(fetching, Sync)
	(waiting, premature) = Sync.update(busy, ApplyResult(id, True))
	(applying, applied) = Sync.update(waiting, BatchResult(id, Ok(batch)))
	(blocked, busy_apply) = Sync.update(applying, Sync)
	(still_applying, duplicate) = Sync.update(blocked, BatchResult(id, Ok(batch)))
	(pending, wrong_ack) = Sync.update(still_applying, ApplyResult(id + 1, True))
	(committed, continuation) = Sync.update(pending, ApplyResult(id, True))
	(next, next_after) = fetch_info(continuation)
	(continuing, stale) = Sync.update(committed, BatchResult(id, Ok(batch)))
	(done, finished) = Sync.update(continuing, BatchResult(next, Ok({ events: [], has_more: False })))
	after == 2 and next != id and next_after == large and
		busy_fetch == Failed(Busy) and premature == None and busy_apply == Failed(Busy) and duplicate == None and wrong_ack == None and stale == None and
			applied == Apply(id, { cursor: large, events: batch.events, has_more: True }) and
				Sync.cursor(applying) == 2 and Sync.cursor(committed) == large and finished == Synced(large) and Sync.cursor(done) == large
}

expect {
	entry = { event_id: 9, event_key: Some("00000000-0000-4000-8000-000000000009"), created_at: None, version: 1, event: SessionDeleted({ session_id: "worker" }) }
	batch = { events: [entry], has_more: False }
	(fetching, first) = Sync.update(Sync.init(3), Sync)
	(id, _) = fetch_info(first)
	(applying, _) = Sync.update(fetching, BatchResult(id, Ok(batch)))
	(retryable, failure) = Sync.update(applying, ApplyResult(id, False))
	(retrying, retry) = Sync.update(retryable, Sync)
	(next, after) = fetch_info(retry)
	(waiting, stale) = Sync.update(retrying, ApplyResult(id, True))
	(reapplied, replay) = Sync.update(waiting, BatchResult(next, Ok(batch)))
	(done, finished) = Sync.update(reapplied, ApplyResult(next, True))
	failure == Failed(ApplyFailure) and stale == None and after == 3 and next != id and
		replay == Apply(next, { cursor: 9, events: [entry], has_more: False }) and finished == Synced(9) and Sync.cursor(done) == 9
}

expect {
	entry = { event_id: 9, event_key: None, created_at: None, version: 1, event: SessionDeleted({ session_id: "worker" }) }
	(fetching, first) = Sync.update(Sync.init(3), Sync)
	(id, _) = fetch_info(first)
	[Ok({ events: [], has_more: True }), Ok({ events: [entry, entry], has_more: False }), Ok({ events: [entry, { ..entry, event_id: 8 }], has_more: False }), Ok({ events: [{ ..entry, event_id: 3 }], has_more: False }), Ok({ events: [{ ..entry, version: 0 }], has_more: False }), Err(InvalidBatch), Err(FetchFailure)].all(
		|result| {
			(failed, effect) = Sync.update(fetching, BatchResult(id, result))
			(_, retry) = Sync.update(failed, Sync)
			(next, after) = fetch_info(retry)
			failure = match result {
				Err(FetchFailure) => FetchFailure
				_ => InvalidBatch
			}
			effect == Failed(failure) and Sync.cursor(failed) == 3 and after == 3 and next != id
		},
	)
}
