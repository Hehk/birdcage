{
  description = "Birdcage development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { nixpkgs, ... }: {
    devShells.x86_64-linux =
      let
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        zig = pkgs.stdenvNoCC.mkDerivation rec {
          pname = "zig";
          version = "0.17.1";
          src = pkgs.fetchurl {
            urls = [
              "https://pkg.hexops.org/zig/zig-x86_64-linux-${version}.tar.xz"
              "https://ziglang.org/download/${version}/zig-x86_64-linux-${version}.tar.xz"
            ];
            hash = "sha256-NYGGPjy8/Q/ODvxoLOfp6T2pZmipd3kdNWom0qfpsXo=";
          };
          patches = [ ./scripts/zig-0.17.1-uring.patch ];
          dontStrip = true;
          installPhase = ''
            mkdir -p $out/bin $out/lib
            cp zig $out/bin/
            cp -r lib $out/lib/zig
          '';
        };
        smolvm = pkgs.stdenvNoCC.mkDerivation rec {
          pname = "smolvm";
          version = "1.37.6";
          src = pkgs.fetchurl {
            url = "https://github.com/smol-machines/smolvm/releases/download/v${version}/smolvm-${version}-linux-x86_64.tar.gz";
            hash = "sha256-8VLWSaLNDrsjgS0KYZT+shlaTvOVBOX9sRWspF9PSNU=";
          };
          nativeBuildInputs = [ pkgs.autoPatchelfHook ];
          buildInputs = [ pkgs.libdrm pkgs.libgbm pkgs.stdenv.cc.cc.lib ];
          dontStrip = true;
          installPhase = ''
            dir=$out/libexec/smolvm
            mkdir -p "$dir" $out/bin
            cp -r smolvm smolvm-bin lib *-template.ext4.zst "$dir/"
            tar -czf "$dir/agent-rootfs.tar.gz" -C agent-rootfs .
            ln -s "$dir/smolvm" $out/bin/smolvm
          '';
        };
        tools = with pkgs; [ zig just gnutar gzip coreutils util-linux.bin diffutils ];
      in {
        tools = pkgs.mkShell {
          packages = tools ++ [ pkgs.curl ];
        };
        default = pkgs.mkShell {
          # Why does enabling debug mode make `zig build` faster?
          #
          # Zig 0.17.1 ships its build driver (Maker) and C translator (translate-c)
          # as source. On a cold build, Zig spends more time optimizing those two
          # tools than they save by running faster. Even after CI restores the Zig
          # cache, a different runner CPU or kernel can force Zig to rebuild them.
          #
          # This switch is meant for people hacking on Zig's build system. We use
          # it to compile the tools in debug mode, trading larger cached binaries
          # for a much shorter wait. It doesn't change the optimization modes we
          # choose in build.zig for Birdcage or the Wasm bridge.
          #
          # On a local cold build this cut `zig build` from 86s to 7s. Recheck
          # when upgrading Zig: compare with and without this variable (unset it,
          # don't set it to 0), using fresh global and local caches for each run.
          # https://ziglang.org/download/0.17.0/release-notes.html#Package-Management
          ZIG_DEBUG_CMD = "1";

          WASMTIME_INCLUDE = "${pkgs.wasmtime.dev}/include";
          WASMTIME_LIB = "${pkgs.wasmtime.lib}/lib";
          packages = tools ++ (with pkgs; [
            smolvm
            pkg-config
            sqlite
            (curl.override { c-aresSupport = true; })
          ]);
        };
      };
  };
}
