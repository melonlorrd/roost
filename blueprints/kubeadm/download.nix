# Several files as one download with one hash. The script writes to $out and can use:
#   fetch <url>             print a file
#   image <folder> <image>  save a container image to $out/images/<folder>
{ pkgs }:
{ name, hash, script }:
pkgs.runCommand name
{
  nativeBuildInputs = with pkgs; [ cacert curl kubernetes-helm libarchive skopeo zstd ];
  outputHashMode = "recursive";
  outputHash = hash;
} ''
  set -o pipefail
  fetch() { curl -fsSL --retry 3 "$1"; }
  image() {
    mkdir -p "$out/images/$1"
    skopeo --insecure-policy --override-os linux --override-arch arm64 --tmpdir "$TMPDIR" \
      copy -q "docker://$2" "docker-archive:$out/images/$1/''${2//[\/:]/_}.tar:$2" "''${@:3}"
  }
  mkdir -p $out/bin
  ${script}
''
