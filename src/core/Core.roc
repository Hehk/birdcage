import pf.Task
import pf.Stderr
import RouterAgent
import Session
import Storage
import Uuid
import WorkerAgent

Core := [].{
	open_storage! : () => Try(Storage, Str)
	open_storage! = || Session.open_storage!().map_err(
		|error| match error {
			StateDirectoryFailed(reason) => state_directory_message(reason)
			CreateStorageDirectoryFailed(io) => "Could not create session storage directory: ${io.detail}"
			LockStorageFailed({ directory, error: lock_error }) => match lock_error.kind {
				WouldBlock => "Another Birdcage server owns the state directory: ${directory}"
				_ => "Could not lock state directory ${directory}: ${lock_error.detail}"
			}
			OpenStorageFailed(storage) => "Could not open session storage: ${Storage.error_message(storage)}"
		},
	)

	list_sessions! : Storage => Try(List(Str), Str)
	list_sessions! = |storage| storage.list_sessions!().map_err(Storage.error_message)

	list_chat! : Storage => Try(List(Storage.ChatEvent), Str)
	list_chat! = |storage| storage.list_chat!().map_err(Storage.error_message)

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

	fail_interrupted_turns! : Storage => Try({}, Str)
	fail_interrupted_turns! = |storage| {
		# TODO: Support explicit resumption from a safe checkpoint without replaying tools.
		turns = storage.interrupted_turns!().map_err(|error| "Could not inspect interrupted turns: ${Storage.error_message(error)}")?
		for { session_id, turn_id } in turns {
			failure = "Turn ${turn_id} in session ${session_id} failed because the server was interrupted. It was not retried."
			storage.record_turn_update!(turn_id, failure, failure).map_err(|error| "Could not mark interrupted turn ${turn_id} as failed: ${Storage.error_message(error)}")?
		}
		Ok({})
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
			# TODO(RELEASE BLOCKER): Retry rejected durable inputs without a restart.
			scheduled = Task.run!(|| process_input!(storage, key, id, input))
			expect scheduled.is_ok()
			scheduled.map_err(|detail| "Could not schedule worker input ${input.event_id}: ${detail}")?
		}
		Ok({})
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

}

process_input! : Storage, Str, Str, Storage.QueuedInput => {}
process_input! = |storage, key, source, input| Task.exclusive!(
	input.session_id,
	|| match run_queued_input!(storage, input, key) {
		Ok({}) => {}
		Err(detail) => Stderr.line!("Message ${source}: ${detail}")
	},
)

run_queued_input! : Storage, Storage.QueuedInput, Str => Try({}, Str)
run_queued_input! = |storage, input, key| {
	id = input.session_id
	claimed = storage.claim_input!(input).map_err(|error| "Could not claim input for session ${id}: ${Storage.error_message(error)}")?
	finish_turn!(storage, id, claimed, key)
}

finish_turn! : Storage, Str, Storage.ClaimedInput, Str => Try({}, Str)
finish_turn! = |storage, id, claimed, key| {
	result = match Session.continue!(storage, id) {
		Ok(conversation) => WorkerAgent.run!(storage, conversation, WorkerAgent.live(key))
		Err(error) => Err(continue_session_message(id, error))
	}
	{ outcome, failed } = match result {
		Ok(answer) => { outcome: answer, failed: False }
		Err(detail) => { outcome: "Session ${id} failed: ${detail}", failed: True }
	}
	update = RouterAgent.completion_update!(key, { instruction: claimed.text, outcome, failed })
	storage.record_turn_update!(claimed.turn_id, outcome, update).map_err(|error| "Could not record outcome for session ${id}: ${Storage.error_message(error)}")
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
