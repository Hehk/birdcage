default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
ci *args: setup
    @mkdir -p build
    @ROC=.tools/roc/roc lib/roc-config/build.sh config/main.roc build/ci
    @build/ci "$@"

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

lint: build
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build
