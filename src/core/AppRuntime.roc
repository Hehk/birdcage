import pf.Mailbox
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
	Receipt : Try(Str, Str)
	Inbox : Mailbox({ action : App.Action, reply_to : Storage.Option(Mailbox(Receipt)) })

	submit! : Inbox, App.Submission => Try({}, [Closed])
	submit! = |inbox, submission| inbox.cast!({ action: Submit(submission), reply_to: None })

	# One owner orders deliveries and commits. No model or tool runs on this fiber.
	run! : Inbox, Storage, Str, List(Str) => {}
	run! = |inbox, storage, key, pending| {
		(initial, loads) = App.init(pending)
		(started, _) = drain!(inbox, storage, key, initial, loads)
		var $state = started
		while True {
			{ action, reply_to } = match inbox.receive!() {
				Ok(message) => message
				Err(Closed) => return {}
			}
			(next, effects) = App.update($state, action)
			(updated, result) = drain!(inbox, storage, key, next, effects)
			$state = updated
			match (reply_to, result) {
				(Some(reply), Some(value)) => {
					_ = reply.cast!(value)
				}
				(Some(reply), None) => {
					_ = reply.cast!(Err("No pending send"))
				}
				(None, Some(Err(detail))) => Stderr.line!("Message failed: ${detail}")
				_ => {}
			}
		}
	}
}

drain! : AppRuntime.Inbox, Storage, Str, App.State, List(App.Effect) => (App.State, Storage.Option(AppRuntime.Receipt))
drain! = |inbox, storage, key, initial, effects| {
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
						Err(_) => return ($state, Some(Err("Background queue unavailable")))
					}
				}
				match deliver!(storage, delivery) {
					Ok(message) => {
						$reply = match delivery.via {
							Chat | Direct => None
							Create(_) | To(_) => Some(Ok(delivery.to))
							Summary(_) => Some(Ok(message.id.to_str()))
						}
						Some(Delivered(delivery.to, message))
					}
					Err(error) => {
						$reply = Some(Err(error))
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
				work! = || perform!(inbox, storage, key, id, request, job)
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

send! : AppRuntime.Inbox, Str, AgentSession.Request, AgentSession.Send => AppRuntime.Receipt
send! = |inbox, id, request, message| {
	reply : Mailbox(AppRuntime.Receipt)
	reply = Mailbox.new!()
	action = SessionAction(id, SendRequested(request, message))
	result = match inbox.cast!({ action, reply_to: Some(reply) }) {
		Ok({}) => reply.receive!()
		Err(Closed) => Err(Closed)
	}
	reply.close!()
	match result {
		Ok(receipt) => receipt
		Err(Closed) => Err("Application stopped")
	}
}

perform! : AppRuntime.Inbox, Storage, Str, Str, AgentSession.Request, AgentSession.Job => {}
perform! = |inbox, storage, key, id, request, job| {
	router = id == Storage.router_session.id
	event = match job {
		Model(input) => {
			response = if router {
				RouterAgent.model!(key, input)
			} else {
				WorkerAgent.model!(key, input)
			}
			ModelReplied(request, response.map_err(OpenAI.error_message))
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
	match inbox.cast!({ action: SessionAction(id, event), reply_to: None }) {
		Ok({}) => {}
		Err(Closed) => Stderr.line!("Session ${id}: application stopped before job completion")
	}
}

deliver! : Storage, App.Delivery => Try(Storage.Incoming, Str)
deliver! = |storage, { via, to, content }| {
	id = match via {
		Chat => storage.append_user_message!(content)
		Direct => {
			if !Session.is_session_id(to) {
				return Err("Session not found")
			}
			storage.append_session_message!(to, content)
		}
		Summary(from) => return storage.queue_summary!(from, content).map_err(Storage.error_message)
		Create(source) => storage.create_worker!(source, to, content)
		To(source) => storage.send_input!(source, to, content)
	}
	Ok({ id: id.map_err(Storage.error_message)?, role: "user", content })
}
