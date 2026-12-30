default: build

setup:
    @bash scripts/setup.sh

[positional-arguments]
config *args: setup
    @ROC=.tools/roc/roc .tools/roc/roc lib/roc-config/build.roc config/main.roc build/roc-config
    @build/roc-config "$@"

build: setup
    @.tools/roc/roc scripts/build.roc

client: setup
    @rm -rf build/client/bundle
    @mkdir -p build/client/bundle
    @.tools/roc/roc bundle --output-dir build/client/bundle src/event-protocol/main.roc

test-client: setup
    @.tools/roc/roc test tests/sync/main.roc

webserver: build
    @build/birdcage-server

dev: build
    @XDG_STATE_HOME="$PWD/.dev" build/birdcage-server

[positional-arguments]
migration +args: setup
    @.tools/roc/roc scripts/migration.roc "$@"

test: build test-client
    @.tools/roc/roc scripts/test.roc

# Release smoke for a trusted archive (use nix develop .#sync-live).
[positional-arguments]
test-sync-live archive: build
    @python3 tests/sync/live/run.py -- "$1"

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: setup
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build
