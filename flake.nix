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
        client = pkgs.mkShell {
          WABT_ROOT = "${pkgs.wabt}";
          packages = tools ++ (with pkgs; [ curl swift swiftpm swiftPackages.swift-testing wabt ]);
        };
        default = pkgs.mkShell {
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
