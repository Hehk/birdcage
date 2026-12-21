app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd

main! = |_args| {
	Cmd.call!(".tools/roc/roc", ["test", "config/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "scripts/sqlc_gen_roc.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/core/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/webserver/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/repl-protocol/ToolRequest.roc"])?
	Cmd.call!("timeout", ["60", "zig", "test", "-lc", "platform/webserver/scheduler_test.zig"])?
	Cmd.call!("zig", ["build", "test-wasm", "--cache-dir", "build/zig-cache"])?
	Cmd.call!(".tools/roc/roc", ["build", "--opt=dev", "--target=x64glibc", "--output=build/libstorage-test.a", "src/core/StorageTest.roc"])?
	Cmd.call!("zig", ["build", "test-storage", "--cache-dir", "build/zig-cache"])
}
