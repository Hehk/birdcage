platform "birdcage"
	requires {
		main! : List(Str) => I32
	}
	exposes [Env, File, Headers, Host, Http, HttpListener, HttpServer, Process, Random, Runner, Sqlite, Stderr, Stdout, Task]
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
		"roc_file_lock_until_exit": File.lock_until_exit!,
		"roc_file_read": File.read!,
		"roc_file_read_beneath": File.read_beneath!,
		"roc_file_write": File.write!,
		"roc_file_write_beneath": File.write_beneath!,
		"roc_http_listen": HttpListener.listen_raw!,
		"roc_http_send": Http.send!,
		"roc_process_run": Process.run!,
		"roc_random_bytes": Random.bytes!,
		"roc_runner_append": Runner.append!,
		"roc_runner_close": Runner.close!,
		"roc_runner_next": Runner.next!,
		"roc_runner_open": Runner.open!,
		"roc_runner_reply": Runner.reply!,
		"roc_sqlite_begin_immediate": Sqlite.begin_immediate!,
		"roc_sqlite_bind_text": Sqlite.bind_text!,
		"roc_sqlite_close": Sqlite.close!,
		"roc_sqlite_column_text": Sqlite.column_text!,
		"roc_sqlite_enable_wal": Sqlite.enable_wal!,
		"roc_sqlite_exec": Sqlite.exec!,
		"roc_sqlite_finalize": Sqlite.finalize!,
		"roc_sqlite_open": Sqlite.open!,
		"roc_sqlite_prepare": Sqlite.prepare!,
		"roc_sqlite_step": Sqlite.step!,
		"roc_sqlite_version": Sqlite.version!,
		"roc_stderr_line": Stderr.line!,
		"roc_stdout_line": Stdout.line!,
		"roc_task_exclusive": Task.exclusive_boxed!,
		"roc_task_reserve": Task.reserve!,
		"roc_task_run": Task.run_boxed!,
		"roc_task_sleep": Task.sleep!,
		"roc_task_start": Task.start!,
		"roc_workspace_bash": Process.workspace_bash!,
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
import Headers
import Env
import Host
import Http
import HttpListener
import HttpServer
import Random
import Runner
import Sqlite
import Task

main_for_host! : List(Str) => I32
main_for_host! = main!

deferred! : Box(() => {}) => {}
deferred! = |callback| callback.unbox()()

http_dispatch! : Box(HttpListener.RawRequest => HttpListener.Response), HttpListener.RawRequest => HttpListener.Response
http_dispatch! = |callback, request| {
	handler! = callback.unbox()
	handler!(request)
}
