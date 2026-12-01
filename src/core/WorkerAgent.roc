import OpenAI
import Session
import Storage
import Tools

WorkerAgent := [].{
	OnReply : OpenAI.Reply => {}
	Effects : {
		model : (List(OpenAI.InputItem) => Try(List(OpenAI.Reply), OpenAI.Error)),
		tool : (Str, Str, Str => Try(Str, Tools.Error)),
	}

	live : Str -> Effects
	live = |key| {
		model: |input| OpenAI.request!({
			key,
			model: "gpt-6.2-sol",
			input,
			store: False,
			text: { format: { type: "text" } },
			include: ["reasoning.encrypted_content"],
			reasoning: { effort: "medium" },
			tools: Tools.definitions.map(function_tool),
		}),
		tool: Tools.run!,
	}

	run! : Storage, Session.Conversation, Effects, OnReply => Try(Str, Str)
	run! = |storage, conversation, effects, on_reply!| {
		input = conversation.messages.map(OpenAI.message_item)
		run_round!(storage, conversation, effects, input, on_reply!)
	}
}

FunctionTool : { type : Str, name : Str, description : Str, strict : Bool, parameters : { type : Str, properties : Tools.Properties, required : List(Str), additionalProperties : Bool } }

function_tool : Tools.Definition -> FunctionTool
function_tool = |{ name, description, properties, required }| {
	type: "function",
	name,
	description,
	strict: True,
	parameters: { type: "object", properties, required, additionalProperties: False },
}

run_round! : Storage, Session.Conversation, WorkerAgent.Effects, List(OpenAI.InputItem), WorkerAgent.OnReply => Try(Str, Str)
run_round! = |storage, conversation, effects, input, on_reply!| {
	{ id, workspace, .. } = conversation
	model! = effects.model
	tool! = effects.tool
	replies = model!(input).map_err(|error| "${OpenAI.error_message(error)}\nsession_id: ${id}")?
	var $outputs = []
	var $text = []
	for reply in replies {
		match reply {
			Text(text) => {
				Session.append_reply!(storage, id, text).map_err(|error| reply_error_message(id, error))?
				$text = $text.append(text)
			}
			ToolCall(call) => {
				Session.append_tool_record!(storage, id, Call(call)).map_err(|error| tool_record_error_message(id, error))?
				output = tool!(workspace, call.name, call.arguments).map_err(|error| "${tool_error_message(call.call_id, error)}\nsession_id: ${id}")?
				result = { call_id: call.call_id, name: call.name, output }
				Session.append_tool_record!(storage, id, Result(result)).map_err(|error| tool_record_error_message(id, error))?
				$outputs = $outputs.append(OpenAI.tool_output(result.call_id, result.output))
			}
			Reasoning(_) => {}
		}
		on_reply!(reply)
	}
	if $outputs.is_empty() {
		answer = Str.join_with($text, "")
		if answer.trim().is_empty() {
			Err("Model returned no terminal answer\nsession_id: ${id}")
		} else {
			Ok(answer)
		}
	} else {
		next = input.concat(replies.map(OpenAI.replay_item)).concat($outputs)
		run_round!(storage, conversation, effects, next, on_reply!)
	}
}

reply_error_message = |id, error| {
	detail = match error {
		InvalidSessionId => "Invalid session ID"
		AppendReplyFailed(storage) => Storage.error_message(storage)
	}
	"Could not save reply for session ${id}: ${detail}"
}

tool_record_error_message = |id, error| {
	detail = match error {
		InvalidSessionId => "Invalid session ID"
		AppendToolRecordFailed(storage) => Storage.error_message(storage)
	}
	"Could not save tool record for session ${id}: ${detail}"
}

tool_error_message : Str, Tools.Error -> Str
tool_error_message = |call_id, error| match error {
	UnknownTool(name) => "Unknown tool: ${name}"
	InvalidArguments => "Invalid arguments for tool call ${call_id}"
}
