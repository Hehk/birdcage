default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
config *args: setup
    @ROC=.tools/roc/roc .tools/roc/roc lib/roc-config/build.roc config/main.roc build/roc-config
    @build/roc-config "$@"

build: setup
    @.tools/roc/roc scripts/build.roc

webserver: build
    @build/birdcage-server

dev: build
    @XDG_STATE_HOME="$PWD/.dev" build/birdcage-server

[positional-arguments]
migration +args: setup
    @.tools/roc/roc scripts/migration.roc "$@"

test: build
    @.tools/roc/roc scripts/test.roc

# Check restart and replay. Use published for committed writes, 102 for three crashes after 1/0/2 messages, x to block SQLite during POST.
[positional-arguments]
durability scenario="all": build
    @bash tests/durability/setup.sh
    @.tools/roc/roc build --opt=dev --target=x64glibc --output=build/libdurability.a tests/durability/main.roc
    @zig build durability --prefix build --cache-dir build/zig-cache
    @build/bin/durability "$1"

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: setup
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build
