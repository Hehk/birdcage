{
  description = "Birdcage development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { nixpkgs, ... }: {
    devShells.x86_64-linux.default =
      let
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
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
      in
      pkgs.mkShell {
        packages = with pkgs; [
          smolvm
          zig_0_15
          pkg-config
          sqlite
          libevent
          python3
          just
          curl
          gnutar
          gzip
          coreutils
          diffutils
        ];
      };
  };
}
