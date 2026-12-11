app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0/GddgvsGjiNXrHFW6au5i5dUDbTs8FinQdrgE2Gqmw53t.tar.zst" }

import pf.Cmd

main! = |_args| {
	Cmd.call!(".tools/roc/roc", ["test", "src/core/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/webserver/main.roc"])?
	Cmd.call!(".tools/roc/roc", ["test", "src/codemode-protocol/ToolRequest.roc"])?
	Cmd.call!("bash", ["tests/migrations.sh"])?
	Cmd.call!("timeout", ["60", "zig", "test", "-lc", "platform/scheduler_test.zig"])?
	Cmd.call!(".tools/roc/roc", ["build", "--opt=dev", "--target=x64glibc", "--output=build/librouter-test.a", "src/core/router_test.roc"])?
	Cmd.call!("zig", ["build", "test-wasm", "test-router", "--cache-dir", "build/zig-cache"])
}
