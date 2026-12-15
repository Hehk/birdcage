platform "birdcage"
	requires {
		main! : List(Str) => I32
	}
	exposes [Env, File, Hash, Headers, Host, Http, HttpListener, HttpServer, Mailbox, Process, Random, Sandbox, Sqlite, Stderr, Stdout, Task, Wasm]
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
		"roc_file_append_synced": File.append_synced!,
		"roc_file_create_dir_all": File.create_dir_all!,
		"roc_file_create_dir_all_synced": File.create_dir_all_synced!,
		"roc_file_create_synced": File.create_synced!,
		"roc_file_lock_until_exit": File.lock_until_exit!,
		"roc_file_read_beneath": File.read_beneath!,
		"roc_file_read_bytes": File.read_bytes!,
		"roc_file_read_synced_bytes": File.read_synced_bytes!,
		"roc_file_real_path": File.real_path!,
		"roc_file_remove_tree": File.remove_tree!,
		"roc_file_replace_beneath": File.replace_beneath!,
		"roc_file_shrink_synced": File.shrink_synced!,
		"roc_file_temp_dir": File.temp_dir!,
		"roc_file_write": File.write!,
		"roc_hash_sha256": Hash.sha256!,
		"roc_http_bind": HttpListener.bind!,
		"roc_http_close": HttpListener.close!,
		"roc_http_send": Http.send!,
		"roc_http_serve": HttpListener.serve_raw!,
		"roc_mailbox_cast": Mailbox.cast_boxed!,
		"roc_mailbox_close": Mailbox.close!,
		"roc_mailbox_new": Mailbox.new!,
		"roc_mailbox_receive": Mailbox.receive_boxed!,
		"roc_process_monotonic_ms": Process.monotonic_ms!,
		"roc_process_run": Process.run!,
		"roc_random_bytes": Random.bytes!,
		"roc_sandbox_bash": Sandbox.bash!,
		"roc_sqlite_begin_immediate": Sqlite.begin_immediate!,
		"roc_sqlite_bind": Sqlite.bind!,
		"roc_sqlite_close": Sqlite.close!,
		"roc_sqlite_enable_wal": Sqlite.enable_wal!,
		"roc_sqlite_exec": Sqlite.exec!,
		"roc_sqlite_finalize": Sqlite.finalize!,
		"roc_sqlite_open": Sqlite.open!,
		"roc_sqlite_prepare": Sqlite.prepare!,
		"roc_sqlite_row": Sqlite.row!,
		"roc_sqlite_step": Sqlite.step!,
		"roc_sqlite_version": Sqlite.version!,
		"roc_stderr_line": Stderr.line!,
		"roc_stdout_line": Stdout.line!,
		"roc_task_exclusive": Task.exclusive_boxed!,
		"roc_task_reserve": Task.reserve!,
		"roc_task_run": Task.run_boxed!,
		"roc_task_sleep": Task.sleep!,
		"roc_task_start": Task.start!,
		"roc_wasm_cancel": Wasm.cancel!,
		"roc_wasm_eval": Wasm.eval!,
		"roc_wasm_resume": Wasm.resume!,
	}
	targets: {
		x64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

import Stdout
import Stderr
import File
import Hash
import Headers
import Env
import Host
import Http
import HttpListener
import HttpServer
import Mailbox
import Process
import Random
import Sqlite
import Task
import Wasm
import Sandbox

main_for_host! : List(Str) => I32
main_for_host! = main!

deferred! : Box(() => {}) => {}
deferred! = |callback| callback.unbox()()

http_dispatch! : Box(HttpListener.RawRequest => HttpListener.Response), HttpListener.RawRequest => HttpListener.Response
http_dispatch! = |callback, request| {
	handler! = callback.unbox()
	handler!(request)
}
