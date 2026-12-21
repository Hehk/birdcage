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
    @mkdir -p build/client
    @.tools/roc/roc glue .tools/roc/ZigGlue.roc build/client platform/client/main.roc
    @.tools/roc/roc build --opt=dev --target=x64glibc --output=build/client/libbirdcage.a src/client/main.roc
    @zig build-obj -O ReleaseSmall -fPIC -lc --dep abi -Mroot=platform/client/bridge.zig -Mabi=build/client/roc_platform_abi.zig -femit-bin=build/client/bridge.o
    @zig ar rcs build/client/libbirdcage.a build/client/bridge.o
    @# SwiftPM doesn't track changes to archives outside the package. Force a relink.
    @rm -f build/swift/debug/birdcage-client build/swift/debug/BirdcagePackageTests.xctest

swift_flags := '--package-path client --scratch-path "$PWD/build/swift" -Xlinker "-L$PWD/build/client" -Xlinker -z -Xlinker noexecstack'

client: client-lib
    @swift build {{swift_flags}}

test-client: client-lib
    @.tools/roc/roc test src/client/main.roc
    @swift test {{swift_flags}}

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
    @rm -rf build
