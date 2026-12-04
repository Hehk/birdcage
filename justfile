default: build

setup:
    @bash scripts/setup.sh

build: setup
    @.tools/roc/roc scripts/build.roc

webserver: build
    @build/birdcage-server

dev: build
    @XDG_STATE_HOME="$PWD/.dev" build/birdcage-server

test: build
    @.tools/roc/roc scripts/test.roc

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: build
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build
