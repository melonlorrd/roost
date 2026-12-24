{ lib, pkgs, download, node, podSubnet
, version ? "0.29.0", hash ? "sha256-8q8VPoJZIbIErv3sDDNfte17N+wMJZyg+6OJz2mK96Q=", ... }:
let
  release = download {
    name = "flannel-${version}";
    inherit hash;
    script = ''
      fetch https://github.com/flannel-io/flannel/releases/download/v${version}/kube-flannel.yml > $out/manifest.yaml
      for i in $(sed -n 's/^ *image: //p' $out/manifest.yaml | sort -u); do image node $i; done
    '';
  };
in
{
  artifacts.flannel = release;
  manifest = pkgs.runCommand "flannel.yaml" { } ''
    sed -e 's|10.244.0.0/16|${podSubnet}|' \
      ${lib.optionalString (node.privateIp != null) "-e 's|^\\( *\\)- --kube-subnet-mgr|&\\n\\1- --iface=private|'"} \
      ${release}/manifest.yaml > $out
  '';
}
