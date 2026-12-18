import config.Config
import config.Value

Sqlc := { plugins : List(Sqlc.Plugin), sql : List(Sqlc.Sql) }.{
	Plugin : { name : Str, env : List(Str), process : { cmd : Str, format : [Json, Protobuf] } }
	Sql : { engine : [Sqlite, Postgresql, Mysql], schema : Str, queries : Str, codegen : List(Codegen) }
	Codegen : { plugin : Str, out : Str }

	v2 : Sqlc -> Config.Document
	v2 = |{ plugins, sql }| { value: Value.from({ version: "2", plugins, sql }), issues: [] }
}
