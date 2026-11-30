default: build

setup:
    @bash scripts/setup.sh

build: setup
    @.tools/roc/roc scripts/build.roc

[positional-arguments]
cli *args: build
    @cargo run --quiet --bin birdcage -- "$@"

web-server: build
    @cargo run --quiet --bin birdcage-server

test: build
    @.tools/roc/roc scripts/test.roc

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: build
    @.tools/roc/roc scripts/lint.roc

clean:
    @cargo clean
    @rm -rf build
