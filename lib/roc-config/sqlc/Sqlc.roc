import config.Config
import config.Yaml

Sqlc := { plugins : List(Sqlc.Plugin), sql : List(Sqlc.Sql) }.{
	Plugin : { name : Str, env : List(Str), process : { cmd : Str, format : [Json, Protobuf] } }
	Sql : { engine : [Sqlite, Postgresql, Mysql], schema : Str, queries : Str, codegen : List(Codegen) }
	Codegen : { plugin : Str, out : Str }

	file : Sqlc -> Config.File
	file = |config| {
		yaml = Map([
			("version", Text("2")),
			("plugins", Seq(config.plugins.map(plugin_yaml))),
			("sql", Seq(config.sql.map(sql_yaml))),
		])
		Config.text(Yaml.encode(yaml))
	}
}

plugin_yaml : Sqlc.Plugin -> Yaml
plugin_yaml = |plugin| {
	format = match plugin.process.format {
		Json => "json"
		Protobuf => "protobuf"
	}
	Map([
		("name", Text(plugin.name)),
		("env", Seq(plugin.env.map(|name| Text(name)))),
		("process", Map([("cmd", Text(plugin.process.cmd)), ("format", Text(format))])),
	])
}

sql_yaml : Sqlc.Sql -> Yaml
sql_yaml = |sql| {
	engine = match sql.engine {
		Sqlite => "sqlite"
		Postgresql => "postgresql"
		Mysql => "mysql"
	}
	codegen = sql.codegen.map(|gen| Map([("plugin", Text(gen.plugin)), ("out", Text(gen.out))]))
	Map([
		("engine", Text(engine)),
		("schema", Text(sql.schema)),
		("queries", Text(sql.queries)),
		("codegen", Seq(codegen)),
	])
}
