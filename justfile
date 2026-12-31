default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
config *args: setup
    @.tools/roc/roc scripts/build.roc config
    @.tools/roc/roc --opt=interpreter config/main.roc "$@"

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

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: setup
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build lib/roc-config/targets
