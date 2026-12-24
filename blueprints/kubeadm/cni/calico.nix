{ pkgs, download, podSubnet
, version ? "3.33.1", hash ? "sha256-T/AuxXDR2XQ3FMn0Vo1VevA5iigjtxvmU7pu0JDP9D8=", ... }:
let
  release = download {
    name = "calico-${version}";
    inherit hash;
    script = ''
      fetch https://raw.githubusercontent.com/projectcalico/calico/v${version}/manifests/calico.yaml > $out/manifest.yaml
      for i in $(sed -n 's/^ *image: //p' $out/manifest.yaml | sort -u); do image node $i; done
    '';
  };
in
{
  artifacts.calico = release;
  # Calico would otherwise take the address of the first interface, where VMs can't reach each other.
  manifest = pkgs.runCommand "calico.yaml" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
    yq '(select(.kind == "DaemonSet") | .spec.template.spec.containers[] | select(.name == "calico-node") | .env) += [
      {"name": "IP_AUTODETECTION_METHOD", "value": "kubernetes-internal-ip"},
      {"name": "CALICO_IPV4POOL_CIDR", "value": "${podSubnet}"}
    ]' ${release}/manifest.yaml > $out
  '';
}
