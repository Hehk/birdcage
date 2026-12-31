default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
config *args: setup
    @ROC=.tools/roc/roc .tools/roc/roc lib/roc-config/build.roc config/main.roc build/roc-config
    @build/roc-config "$@"

build: setup
    @.tools/roc/roc scripts/build.roc

interpreter:
    @bash scripts/build-interpreter.sh

webserver: build
    @build/birdcage-server

dev: build
    @XDG_STATE_HOME="$PWD/.dev" build/birdcage-server

[positional-arguments]
migration +args: setup
    @.tools/roc/roc scripts/migration.roc "$@"

test: build
    @.tools/roc/roc scripts/test.roc

# Run in the default Nix shell on Linux x86_64 (io_uring), with Node.js for the ABI smoke test.
# A missing default artifact is built from pinned Roc source (network or ROC_SOURCE_ARCHIVE).
[positional-arguments]
test-interpreter artifact="build/repl/interpreter.wasm": build
    @if [ "$1" = build/repl/interpreter.wasm ] && [ ! -f "$1" ]; then just interpreter; fi
    @node platform/interpreter/smoke.mjs "$1"
    @BIRDCAGE_TEST_INTERPRETER="$1" zig build test-interpreter --cache-dir build/zig-cache

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: setup
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build
