platform "BirdcageClient"
	requires {
		events_path : I64 -> Str,
		message_body : Str, Str, Str -> Str,
		page : I64, Str -> Str
	}
	exposes []
	packages {}
	provides {
		"roc_events_path": events_path_for_host,
		"roc_message_body": message_body_for_host,
		"roc_page": page_for_host,
	}
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

events_path_for_host : I64 -> Str
events_path_for_host = events_path

message_body_for_host : Str, Str, Str -> Str
message_body_for_host = message_body

page_for_host : I64, Str -> Str
page_for_host = page
