import AgentIO
import Codemode
import "../../codemode-platform/router/Tools.roc" as router_tools : Str
import OpenAI
import RouterTurn
import Storage

RouterAgent := [].{
	live = |key| |input| AgentIO.request!(key, router_tools, input)

	run! : Storage, Str, (Str => Try({}, Str)), (List(OpenAI.InputItem) => Try(List(OpenAI.Reply), OpenAI.Error)) => Try({}, Str)
	run! = |storage, id, wake!, model!| {
		pending = storage.unrouted_content!(id).map_err(Storage.error_message)?
		for message in pending {
			log = storage.router_log!(id).map_err(Storage.error_message)?
			recent_chat = storage.recent_chat!(id).map_err(Storage.error_message)?
			runtime = Codemode.{ agent: Router(id, wake!), storage }
			var $next = RouterTurn.init(id, message, recent_chat, log)
			while True {
				(state, cmd) = $next
				action = match cmd {
					RequestModel(input) => ModelReplied(model!(input).map_err(OpenAI.error_message))
					RunTool(call) => ToolCompleted(AgentIO.run_tool!(runtime, call))
					Record(entry) => {
						storage.append_router_event!(id, entry).map_err(Storage.error_message)?
						Recorded
					}
					Finish(text) => return storage.finish_route!(id, text).map_err(Storage.error_message)
					Fail(detail) => return storage.finish_route!(id, "Routing stopped for message ${id}: ${detail}").map_err(Storage.error_message)
					LeaveOpen(detail) => return Err(detail)
				}
				$next = RouterTurn.update(state, action)
			}
		}
		Ok({})
	}
}
