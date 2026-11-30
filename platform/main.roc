platform "birdcage"
	requires {
		main! : List(Str) => I32
	}
	exposes [Env, File, Host, Http, HttpListener, HttpServer, Process, Random, Sqlite, Stderr, Stdout]
	packages {}
	provides {
		"roc_deferred": deferred!,
		"roc_http_dispatch": http_dispatch!,
		"roc_main": main_for_host!,
	}
	hosted {
		"roc_defer": Host.defer!,
		"roc_env_var": Env.var!,
		"roc_exit_code": Host.exit_code!,
		"roc_file_append": File.append!,
		"roc_file_create_dir_all": File.create_dir_all!,
		"roc_file_create_new": File.create_new!,
		"roc_file_directory_path": File.directory_path!,
		"roc_file_list_directories": File.list_directories!,
		"roc_file_list_files": File.list_files!,
		"roc_file_read": File.read!,
		"roc_file_read_beneath": File.read_beneath!,
		"roc_file_write": File.write!,
		"roc_file_write_beneath": File.write_beneath!,
		"roc_http_listen": HttpListener.listen!,
		"roc_http_send": Http.send!,
		"roc_process_run": Process.run!,
		"roc_random_bytes": Random.bytes!,
		"roc_sqlite_version": Sqlite.version!,
		"roc_stderr_line": Stderr.line!,
		"roc_stdout_line": Stdout.line!,
	}
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Process
import Stdout
import Stderr
import File
import Env
import Host
import Http
import HttpListener
import HttpServer
import Random
import Sqlite

main_for_host! : List(Str) => I32
main_for_host! = main!

deferred! : Box(() => {}) => {}
deferred! = |callback| callback.unbox()()

http_dispatch! : Box(HttpServer.Handler), HttpServer.Request => HttpServer.Response
http_dispatch! = |callback, path| {
	handler! = callback.unbox()
	handler!(path)
}
