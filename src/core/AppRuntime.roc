import pf.Task
import pf.Stderr
import AgentIO
import AgentSession
import App
import OpenAI
import Repl
import RouterAgent
import Session
import Storage
import WorkerAgent

AppRuntime := [].{
	Event : [Send(AgentSession.Send), Model(List(OpenAI.Reply)), ModelFailed(Str), Tool(Str), ToolFailed(Str)]
	Incoming : [Submit(App.Submission), From({ id : Str, request : AgentSession.Request, event : Event })]
	Error : [Busy, UnknownSession, SubmitFailed(Str)]
	Reply : [Saved(Str), Rejected(Error)]

	send! : Incoming => Try(Str, Error)
	send! = |event| {
		text = Task.call!(Json.to_str(event)).map_err(|Closed| SubmitFailed("Application stopped"))?
		response : Try(Reply, _)
		response = Json.parse(text)
		match response {
			Ok(Saved(receipt)) => Ok(receipt)
			Ok(Rejected(error)) => Err(error)
			Err(_) => Err(SubmitFailed("Invalid application reply"))
		}
	}

	# One owner orders deliveries and commits. No model or tool runs on this fiber.
	run! : Storage, Str, List(Str) => {}
	run! = |storage, key, pending| {
		(initial, loads) = App.init(pending)
		(started, _) = drain!(storage, key, initial, loads)
		var $state = started
		while True {
			{ message, needs_reply } = match Task.receive!() {
				Ok(envelope) => envelope
				Err(Closed) => return {}
			}
			incoming : Try(Incoming, _)
			incoming = Json.parse(message)
			(updated, receipt) = match incoming {
				Err(_) => {
					Stderr.line!("Invalid application message")
					($state, Some(Rejected(SubmitFailed("Invalid application message"))))
				}
				Ok(event) => {
					(next, effects) = App.update($state, action(event))
					drain!(storage, key, next, effects)
				}
			}
			$state = updated
			if needs_reply {
				reply = match receipt {
					Some(value) => value
					None => Rejected(SubmitFailed("No pending send"))
				}
				Task.reply!(Json.to_str(reply))
			}
		}
	}
}

action : AppRuntime.Incoming -> App.Action
action = |incoming| match incoming {
	Submit(submission) => Submit(submission)
	From({ id, request, event }) => {
		message = match event {
			Send(send) => SendRequested(request, send)
			Model(replies) => ModelReplied(request, Ok(replies))
			ModelFailed(detail) => ModelReplied(request, Err(detail))
			Tool(output) => ToolCompleted(request, Ok(output))
			ToolFailed(detail) => ToolCompleted(request, Err(detail))
		}
		SessionAction(id, message)
	}
}

drain! : Storage, Str, App.State, List(App.Effect) => (App.State, Storage.Option(AppRuntime.Reply))
drain! = |storage, key, initial, effects| {
	var $state = initial
	var $queue = effects
	var $reply = None
	var $slot = None
	while True {
		(effect, remaining) = match $queue {
			[] => break
			[first, .. as rest] => (first, rest)
		}
		$queue = remaining
		resulting_action = match effect {
			Deliver(delivery) => {
				# Reserve capacity before accepting a new session. Corrections need no new job.
				if $slot == None and !$state.sessions.contains(delivery.to) {
					$slot = match Task.reserve!() {
						Ok(slot) => Some(slot)
						Err(_) => return ($state, Some(Rejected(Busy)))
					}
				}
				match deliver!(storage, delivery) {
					Ok({ message, receipt }) => {
						$reply = Some(Saved(receipt))
						Some(Delivered(delivery.to, message))
					}
					Err(error) => {
						$reply = Some(Rejected(error))
						None
					}
				}
			}
			Load(id) => {
				opening = if id == Storage.router_session.id {
					RouterAgent.load!(storage)
				} else {
					WorkerAgent.load!(storage, key, id)
				}
				match opening {
					Ok(value) => Some(Loaded(id, value))
					Err(detail) => Some(Interrupted(id, detail))
				}
			}
			Commit(id, turn, write) => {
				result = if id == Storage.router_session.id {
					RouterAgent.commit!(storage, turn, write)
				} else {
					WorkerAgent.commit!(storage, id, turn, write)
				}
				match result {
					Ok(ack) => Some(SessionAction(id, Committed(ack)))
					Err(error) => Some(Interrupted(id, Storage.error_message(error)))
				}
			}
			Launch(id, request, job) => {
				work! = || perform!(storage, key, id, request, job)
				match $slot {
					Some(slot) => {
						Task.start!(slot, Box.box(work!))
						$slot = None
						None
					}
					None => match Task.run!(work!) {
						Ok({}) => None
						Err(error) => Some(Interrupted(id, Str.inspect(error)))
					}
				}
			}
			Report(id, detail) => {
				Stderr.line!("Session ${id}: ${detail}")
				None
			}
		}
		match resulting_action {
			Some(event) => {
				(next, follow_up) = App.update($state, event)
				$state = next
				$queue = follow_up.concat($queue)
			}
			None => {}
		}
	}
	match $slot {
		Some(slot) => Task.start!(slot, Box.box(|| {}))
		None => {}
	}
	($state, $reply)
}

perform! : Storage, Str, Str, AgentSession.Request, AgentSession.Job => {}
perform! = |storage, key, id, request, job| {
	router = id == Storage.router_session.id
	event = match job {
		Model(input) => {
			response = if router {
				RouterAgent.model!(key, input)
			} else {
				WorkerAgent.model!(key, input)
			}
			match response {
				Ok(replies) => Model(replies)
				Err(error) => ModelFailed(OpenAI.error_message(error))
			}
		}
		Tool(call) => {
			send! = |message| AppRuntime.send!(From({ id, request, event: Send(message) })).map_err(
				|error| match error {
					Busy => "Background queue unavailable"
					UnknownSession => "Session not found"
					SubmitFailed(detail) => detail
				},
			)
			runtime = Repl.{
				storage,
				agent: if router {
					Router
				} else {
					Worker(id)
				},
				send: send!,
			}
			match AgentIO.run_tool!(runtime, call) {
				Ok(output) => Tool(output)
				Err(detail) => ToolFailed(detail)
			}
		}
	}
	completion : AppRuntime.Incoming
	completion = From({ id, request, event })
	match Task.cast!(Json.to_str(completion)) {
		Ok({}) => {}
		Err(Closed) => Stderr.line!("Session ${id}: application stopped before job completion")
	}
}

deliver! : Storage, App.Delivery => Try({ message : Storage.Incoming, receipt : Str }, AppRuntime.Error)
deliver! = |storage, { via, to, content }| match via {
	Chat => {
		id = storage.append_user_message!(content).map_err(submit_error)?
		Ok({ message: { id, role: "user", content }, receipt: id.to_str() })
	}
	Direct => {
		if !Session.is_session_id(to) {
			return Err(UnknownSession)
		}
		{ id, input } = storage.append_session_message!(to, content).map_err(
			|error| match error {
				NotFound => UnknownSession
				_ => submit_error(error)
			},
		)?
		Ok({ message: { id: input, role: "user", content }, receipt: id.to_str() })
	}
	Summary(from) => {
		message = storage.queue_summary!(from, content).map_err(submit_error)?
		Ok({ message, receipt: message.id.to_str() })
	}
	Create(source) => {
		id = storage.create_worker!(source, to, content).map_err(submit_error)?
		Ok({ message: { id, role: "user", content }, receipt: to })
	}
	To(source) => {
		id = storage.send_input!(source, to, content).map_err(submit_error)?
		Ok({ message: { id, role: "user", content }, receipt: to })
	}
}

submit_error = |error| SubmitFailed(Storage.error_message(error))
