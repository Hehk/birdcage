{ buildEnv, closureInfo, writeShellScriptBin, bash, coreutils, diffutils, findutils,
  gawk, gnugrep, gnused, gnutar, gzip, bubblewrap, util-linux }:
let
  tools = buildEnv {
    name = "birdcage-shell-tools";
    paths = [ bash coreutils diffutils findutils gawk gnugrep gnused gnutar gzip ];
    pathsToLink = [ "/bin" ];
  };
  closure = closureInfo { rootPaths = [ tools ]; };
in writeShellScriptBin "birdcage-workspace-bash" ''
  set -eu
  mounts=()
  while IFS= read -r path; do mounts+=(--ro-bind "$path" "$path"); done < ${closure}/store-paths

  ulimit -c 0
  ulimit -v 262144
  ulimit -f 65536
  exec ${util-linux}/bin/setpriv --no-new-privs --pdeathsig KILL \
    ${coreutils}/bin/timeout --foreground --signal=KILL 30s \
    ${bubblewrap}/bin/bwrap --unshare-all --unshare-user --disable-userns \
    --die-with-parent --new-session --cap-drop ALL --clearenv \
    "''${mounts[@]}" --ro-bind ${tools}/bin /bin --symlink /bin /usr/bin \
    --dev /dev --proc /proc --remount-ro /proc --size 67108864 --tmpfs /tmp \
    --bind "$1" /workspace --remount-ro / --chdir /workspace \
    --setenv PATH /bin --setenv HOME /tmp -- /bin/bash --noprofile --norc \
    -c 'ulimit -u 128 && exec /bin/bash --noprofile --norc -c "$1"' bash "$2"
''
