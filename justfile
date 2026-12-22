default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
config *args: setup
    @ROC=.tools/roc/roc .tools/roc/roc lib/roc-config/build.roc config/main.roc build/roc-config
    @build/roc-config "$@"

build: setup
    @.tools/roc/roc scripts/build.roc

client-lib: setup
    @bash scripts/build-client.sh

client: client-lib
    @rm -rf build/BirdcageClient
    @mkdir -p build/BirdcageClient
    @cp -R client/Package.swift client/Sources client/Tests build/BirdcageClient/

test-client: client
    @.tools/roc/roc test src/client/main.roc
    @swift test --package-path build/BirdcageClient --scratch-path build/swift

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
    @rm -rf build client/Sources/CBirdcage/generated
