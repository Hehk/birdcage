{
  description = "Birdcage development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { nixpkgs, ... }: {
    devShells.x86_64-linux.default =
      let
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        zig = pkgs.stdenvNoCC.mkDerivation rec {
          pname = "zig";
          version = "0.17.1";
          src = pkgs.fetchurl {
            url = "https://ziglang.org/download/${version}/zig-x86_64-linux-${version}.tar.xz";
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
      in
      pkgs.mkShell {
        BIRDCAGE_BASH_TOOLBOX = pkgs.callPackage ./codemode-platform/bash.nix {};
        WASMTIME_INCLUDE = "${pkgs.wasmtime.dev}/include";
        WASMTIME_LIB = "${pkgs.wasmtime.lib}/lib";
        packages = with pkgs; [
          bubblewrap
          zig
          lld
          pkg-config
          sqlite
          just
          (curl.override { c-aresSupport = true; })
          gnutar
          gzip
          coreutils
          diffutils
        ];
      };
  };
}
