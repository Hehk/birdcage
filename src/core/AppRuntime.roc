import pf.Mailbox
import pf.Task
import pf.Stderr
import AgentIO
import AgentSession
import App
import Repl
import RouterAgent
import Session
import Storage
import WorkerAgent

AppRuntime := [].{
	Receipt : Try(Str, Str)
	DeleteResult : Try({}, Storage.Error)
	Inbox : Mailbox([Action(App.Action(Mailbox(Receipt))), Delete(Str, Mailbox(DeleteResult))])

	submit! : Inbox, App.Submission => Try({}, [Closed])
	submit! = |inbox, submission| inbox.send!(Action(Submit(submission)))

	delete_session! : Inbox, Str => Try(DeleteResult, [Closed])
	delete_session! = |inbox, id| ask!(inbox, |reply| Delete(id, reply))

	# One owner orders deliveries and commits. No model or tool runs on this fiber.
	run! : Inbox, Storage, Str, List(Str) => {}
	run! = |inbox, storage, key, pending| {
		(initial, loads) = App.init(pending)
		var $state = drain!(inbox, storage, key, initial, loads)
		while True {
			match inbox.receive!() {
				Ok(Action(action)) => {
					(next, effects) = App.update($state, action)
					$state = drain!(inbox, storage, key, next, effects)
				}
				Ok(Delete(id, reply)) => {
					result = storage.delete_session!(id)
					if result.is_ok() {
						$state = App.remove($state, id)
					}
					_ = reply.send!(result)
				}
				Err(Closed) => return {}
			}
		}
	}
}

drain! : AppRuntime.Inbox, Storage, Str, App.State, List(App.Effect(Mailbox(AppRuntime.Receipt))) => App.State
drain! = |inbox, storage, key, initial, effects| {
	var $state = initial
	var $queue = effects
	while True {
		(effect, remaining) = match $queue {
			[] => break
			[first, .. as rest] => (first, rest)
		}
		$queue = remaining
		resulting_action = match effect {
			Deliver(delivery) => Some(DeliveryFinished(delivery, deliver!(storage, delivery)))
			Send(mailbox, value) => {
				_ = mailbox.send!(value)
				None
			}
			Load(id) => {
				opening = if id == Storage.router_session_id {
					RouterAgent.load!(storage)
				} else {
					WorkerAgent.load!(storage, id)
				}
				match opening {
					Ok(value) => Some(Loaded(id, value))
					Err(detail) => Some(Interrupted(id, detail))
				}
			}
			Commit(id, turn, write) => {
				match AgentIO.commit!(storage, id, turn, write) {
					Ok(ack) => Some(SessionAction(id, Committed(ack)))
					Err(error) => Some(Interrupted(id, Storage.error_message(error)))
				}
			}
			Launch(id, request, job) => match Task.run!(|| perform!(inbox, storage, key, id, request, job)) {
				Ok({}) => None
				Err(error) => Some(Interrupted(id, Str.inspect(error)))
			}
			GenerateMetadata(id, opening) => {
				if $state.sessions.contains(id) {
					_ = Task.run!(|| WorkerAgent.generate_metadata!(storage, key, id, opening))
				}
				None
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
	$state
}

ask! = |inbox, build| {
	reply = Mailbox.new!()
	result = match inbox.send!(build(reply)) {
		Ok({}) => reply.receive!()
		Err(Closed) => Err(Closed)
	}
	reply.close!()
	result
}

send! : AppRuntime.Inbox, Str, AgentSession.Request, AgentSession.Send => AppRuntime.Receipt
send! = |inbox, id, request, message| ask!(inbox, |reply| Action(SendRequested(id, request, message, reply))) ?? Err("Application stopped")

perform! : AppRuntime.Inbox, Storage, Str, Str, AgentSession.Request, AgentSession.Job => {}
perform! = |inbox, storage, key, id, request, job| {
	router = id == Storage.router_session_id
	event = match job {
		Model(conversation) => {
			response = if router {
				RouterAgent.model!(key, conversation)
			} else {
				WorkerAgent.model!(key, conversation)
			}
			ModelReplied(request, response)
		}
		Tool(call) => {
			runtime = Repl.{
				storage,
				agent: if router {
					Router
				} else {
					Worker(id)
				},
				send: |message| send!(inbox, id, request, message),
			}
			ToolCompleted(request, AgentIO.run_tool!(runtime, call))
		}
	}
	match inbox.send!(Action(SessionAction(id, event))) {
		Ok({}) => {}
		Err(Closed) => Stderr.line!("Session ${id}: application stopped before job completion")
	}
}

deliver! : Storage, App.Delivery(mailbox) => Try(Storage.Incoming, Str)
deliver! = |storage, { via, to, content }| {
	match via {
		Chat => {}
		_ if content.trim().is_empty() => return Err("Expected a nonempty instruction")
		_ => {}
	}
	id = match via {
		Chat => storage.append_user_message!(content)
		Direct => {
			if !Session.is_session_id(to) {
				return Err("Session not found")
			}
			storage.append_session_message!(to, content)
		}
		Summary(from, _) => return storage.queue_summary!(from, content).map_err(Storage.error_message)
		Create(turn, _) => storage.create_worker!(turn, to, content)
		To(turn, _) => storage.send_input!(turn, to, content)
	}
	Ok({ id: id.map_err(Storage.error_message)?, message: { role: User, content } })
}
