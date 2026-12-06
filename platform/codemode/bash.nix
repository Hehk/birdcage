{ buildEnv, closureInfo, linkFarm, bash, coreutils, diffutils, findutils, gawk,
  gnugrep, gnused, gnutar, gzip }:
let
  tools = buildEnv {
    name = "birdcage-shell-tools";
    paths = [ bash coreutils diffutils findutils gawk gnugrep gnused gnutar gzip ];
    pathsToLink = [ "/bin" ];
  };
  closure = closureInfo { rootPaths = [ tools ]; };
in linkFarm "birdcage-bash-toolbox" {
  bin = "${tools}/bin";
  store-paths = "${closure}/store-paths";
}
