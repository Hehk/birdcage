import pf.Task
import pf.Stderr
import RouterAgent
import Session
import Storage
import Uuid
import WorkerAgent

Core := [].{
	Outcome : { id : Str, answer : Str }
	# TODO(step 5): Remove on_chat! once the concurrent runner publishes updates through chat_events. For now it streams replies during the synchronous command.
	OnChat : Str => {}
	# TODO(step 5): Remove write_update! once the runner handles queued worker completions and calls the router to write updates.
	WriteUpdate : RouterAgent.Completion => Str

	open_storage! : () => Try(Storage, Str)
	open_storage! = || Session.open_storage!().map_err(
		|error| match error {
			StateDirectoryFailed(reason) => state_directory_message(reason)
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${io.detail}"
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	with_storage! = |action!| {
		storage = Session.connect_storage!()?
		result = action!(storage)
		Core.close_storage!(storage)?
		Ok(result)
	}

	close_storage! : Storage => Try({}, Str)
	close_storage! = |storage| storage.close!().map_err(|error| "Could not close session storage: ${Storage.error_message(error)}")

	list_sessions! : Storage => Try(List(Str), Str)
	list_sessions! = |storage| storage.list_sessions!().map_err(Storage.error_message)

	submit_message! : Storage, Str => Try(Str, Str)
	submit_message! = |storage, message| storage.append_user_message!(message).map_err(|error| "Could not save message: ${Storage.error_message(error)}")

	submit_session_message! : Storage, Str, Str => Try(Str, [UnknownSession, SubmitFailed(Str)])
	submit_session_message! = |storage, id, message| {
		if !Session.is_session_id(id) {
			return Err(UnknownSession)
		}
		storage.append_session_message!(id, message).map_err(
			|error| match error {
				NotFound => UnknownSession
				_ => SubmitFailed(Storage.error_message(error))
			},
		)
	}

	recoverable_sources! = |storage| storage.recoverable_sources!().map_err(Storage.error_message)

	process_message! : Storage, Str, Str => Try({}, Str)
	process_message! = |storage, key, id| {
		pending = storage.unrouted_content!(id).map_err(Storage.error_message)?
		for content in pending {
			plan = match RouterAgent.route!(storage, key, content) {
				Ok(decision) => prepare_route!(decision)?
				Err(error) => { reply: "Could not route message ${id}: ${Str.inspect(error)}", instructions: [] }
			}
			_ = storage.queue_route_for_source!(id, plan.reply, plan.instructions).map_err(Storage.error_message)?
		}
		inputs = storage.source_inputs!(id).map_err(Storage.error_message)?
		for input in inputs {
			Task.exclusive!(
				input.session_id,
				|| {
					match run_queued_input!(storage, input, WorkerAgent.live(key), |completion| RouterAgent.completion_update!(key, completion)) {
						Ok(_) => {}
						Err(detail) => Stderr.line!("Message ${id}: ${detail}")
					}
				},
			)
		}
		Ok({})
	}

	message! : Storage, Str, Str, OnChat => Try(Str, Str)
	message! = |storage, key, message, on_chat!| {
		decision = RouterAgent.route!(storage, key, message).map_err(|error| "Could not route message: ${Str.inspect(error)}")?
		{ reply, instructions } = prepare_route!(decision)?
		queued = storage.queue_route!(message, reply, instructions).map_err(|error| "Could not save router decision: ${Storage.error_message(error)}")?
		# TODO(step 5): Remove the inline chat callback when clients can read committed chat events while workers run.
		on_chat!(reply)
		run_queued!(storage, queued, WorkerAgent.live(key), |completion| RouterAgent.completion_update!(key, completion), on_chat!)?
		Ok(reply)
	}

	prepare_route! : RouterAgent.Decision => Try({ reply : Str, instructions : List(Storage.QueuedInstruction) }, Str)
	prepare_route! = |decision| {
		plan = match decision {
			Clarify(question) => { reply: question, instructions: [] }
			Route({ acknowledgment, instructions: assignments }) => {
				var $instructions = []
				for { target, text } in assignments {
					instruction = match target {
						Existing(session_id) => { session_id, create_session: False, text }
						New => {
							session_id = Uuid.v4!().map_err(|RandomFailure(detail)| "Could not generate session ID: ${detail}")?
							{ session_id, create_session: True, text }
						}
					}
					$instructions = $instructions.append(instruction)
				}
				{ reply: acknowledgment, instructions: $instructions }
			}
		}
		Ok(plan)
	}

	run_queued! : Storage, List(Storage.QueuedInput), WorkerAgent.Effects, WriteUpdate, OnChat => Try({}, Str)
	run_queued! = |storage, queued, effects, write_update!, on_chat!| {
		var $errors = []
		for input in queued {
			match run_queued_input!(storage, input, effects, write_update!) {
				# TODO(step 5): Drop this callback when clients read completions from chat_events.
				Ok(update) => on_chat!(update)
				Err(detail) => {
					$errors = $errors.append(detail)
				}
			}
		}
		if $errors.is_empty() {
			Ok({})
		} else {
			Err(Str.join_with($errors, "\n"))
		}
	}

	message_session! : Storage, Str, Str, Str, WorkerAgent.OnReply => Try(Outcome, Str)
	message_session! = |storage, key, id, message, on_reply!| {
		{ workspace, messages, id: _ } = Session.continue!(storage, id).map_err(|error| continue_session_message(id, error))?
		turn = Session.start_turn!(storage, id, message).map_err(|error| "Could not record input for session ${id}: ${Storage.error_message(error)}")?
		input = { id, workspace, messages: messages.append({ role: "user", content: message }) }
		answer = WorkerAgent.run!(storage, input, WorkerAgent.live(key), on_reply!)?
		storage.record_turn_answer!(turn, answer).map_err(|error| "Could not record answer for session ${id}: ${Storage.error_message(error)}")?
		Ok({ id, answer })
	}
}

run_queued_input! : Storage, Storage.QueuedInput, WorkerAgent.Effects, Core.WriteUpdate => Try(Str, Str)
run_queued_input! = |storage, input, effects, write_update!| {
	id = input.session_id
	claimed = storage.claim_input!(input).map_err(|error| "Could not claim input for session ${id}: ${Storage.error_message(error)}")?
	result = match Session.continue!(storage, id) {
		Ok(conversation) => WorkerAgent.run!(storage, conversation, effects, |_reply| {})
		Err(error) => Err(continue_session_message(id, error))
	}
	{ outcome, failed } = match result {
		Ok(answer) => { outcome: answer, failed: False }
		Err(detail) => { outcome: "Session ${id} failed: ${detail}", failed: True }
	}
	# The synchronous path writes the update before starting the next worker.
	# TODO(step 5): Drop write_update! when the runner processes queued completions.
	update = write_update!({ instruction: claimed.text, outcome, failed })
	storage.record_turn_update!(claimed.turn_id, outcome, update).map_err(|error| "Could not record outcome for session ${id}: ${Storage.error_message(error)}")?
	Ok(update)
}

continue_session_message = |id, error| match error {
	InvalidSessionId => "Invalid session ID"
	StateDirectoryFailed(reason) => state_directory_message(reason)
	ReadSessionFailed(NotFound) => "Session not found: ${id}"
	ReadSessionFailed(storage) => "Could not read session ${id}: ${Storage.error_message(storage)}"
	CreateWorkspaceFailed(io) => "Could not create workspace for session ${id}: ${io.detail}"
}

state_directory_message : Session.DirectoryError -> Str
state_directory_message = |error| match error {
	NoStateDirectory => "No state directory: set XDG_STATE_HOME or HOME"
	InvalidHomePath => "HOME is not an absolute path"
}
