default: build

setup:
    @bash scripts/setup.sh

build: setup
    @.tools/roc/roc scripts/build.roc

[positional-arguments]
cli *args: build
    @build/birdcage "$@"

webserver: build
    @build/birdcage-server

test: build
    @.tools/roc/roc scripts/test.roc

# Build once before going offline; `stress` itself downloads nothing.
stress-prepare: build
    @.tools/roc/roc build --opt=dev --target=x64glibc --output=build/libburst.a tests/burst.roc
    @bash scripts/link.sh build/libburst.a build/burst

[positional-arguments]
stress *args:
    @python3 -B tests/stress.py "$@"

fmt: setup
    @.tools/roc/roc scripts/fmt.roc

lint: build
    @.tools/roc/roc scripts/lint.roc

clean:
    @rm -rf build
