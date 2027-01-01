default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
config *args:
    @zig build config -Dconfig-only -- "$@"

build:
    @zig build

webserver: build
    @zig-out/birdcage-server

dev: build
    @XDG_STATE_HOME="$PWD/.dev" zig-out/birdcage-server

[positional-arguments]
migration +args: setup
    @.tools/roc/roc scripts/migration.roc "$@"

test:
    @zig build test

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: setup
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build .zig-cache zig-out lib/roc-config/targets
