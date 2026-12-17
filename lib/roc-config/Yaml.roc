import Config
import Value

Yaml := [].{
	file : Config.Document -> Config.File
	file = |doc| Config.text(encode(doc.value)).report(doc.issues)

	encode : Value -> Str
	encode = |value| "${render(value)}\n"
}

render : Value -> Str
render = |value| match value {
	Text(text) => Json.to_str(text)
	Number(n) => n.to_str()
	Flag(flag) => Json.to_str(flag)
	Seq([]) => "[]"
	Map([]) => "{}"
	Seq(items) => Str.join_with(items.map(|item| "- ${indent(render(item))}"), "\n")
	Map(fields) => Str.join_with(fields.map(render_field), "\n")
}

render_field : (Str, Value) -> Str
render_field = |(key, item)| {
	prefix = "${key_text(key)}:"
	match item {
		Seq([_, ..]) | Map([_, ..]) => "${prefix}\n  ${indent(render(item))}"
		_ => "${prefix} ${render(item)}"
	}
}

indent = |s| s.replace_each("\n", "\n  ")

key_text : Str -> Str
key_text = |key| {
	reserved = ["true", "false", "null", "yes", "no", "on", "off", "y", "n"]
	plain = key.to_utf8().all(|c| (c >= 'a' and c <= 'z') or c == '_' or c == '-')
	if (plain and !key.is_empty() and !key.starts_with("-") and !reserved.contains(key)) key else Json.to_str(key)
}

expect Yaml.encode(Map([("on", Seq([Text("push")])), ("name", Text("true"))])) == "\"on\":\n  - \"push\"\nname: \"true\"\n"
expect Yaml.encode(Map([("a: b", Text("hello\n\"world\""))])) == "\"a: b\": \"hello\\n\\\"world\\\"\"\n"

expect {
	jobs : List({ enabled : Bool, engine : [Sqlite, Mysql], retries : U64 })
	jobs = [{ enabled: True, engine: Sqlite, retries: 2 }]
	file = Yaml.file({ value: Value.from({ jobs: jobs }), issues: [Warning("review")] })
	file.content() == "jobs:\n  - enabled: true\n    engine: \"sqlite\"\n    retries: 2\n" and file.issues() == [Warning("review")]
}
