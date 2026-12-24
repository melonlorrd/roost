# `values` are Helm values. An image that only they need isn't bundled: nodes pull it.
{ lib, pkgs, download, kubernetesVersion
, version ? "1.20.6", hash ? "sha256-YJzLz1ND9nKuDepfQRu9uKDzj/AiA/bNHEGRcfRLfjU=", values ? { }, ... }:
let
  defaults = {
    # Cilium's own default pod range contains the private network, 10.100.0.0/16.
    ipam.mode = "kubernetes";
    operator.replicas = 1;
    hubble.enabled = false;
    # The bundled images have no digest.
    image.useDigest = false;
    operator.image.useDigest = false;
    envoy.image.useDigest = false;
  };
  render = values: chart: "helm template cilium ${chart} --namespace kube-system --kube-version ${kubernetesVersion} --values ${pkgs.writeText "values.json" (builtins.toJSON values)}";
  release = download {
    name = "cilium-${version}";
    inherit hash;
    script = ''
      fetch https://helm.cilium.io/cilium-${version}.tgz > $out/chart.tgz
      for i in $(${render defaults "$out/chart.tgz"} | sed -nE 's/^ *image: "?([^"]+)"?$/\1/p' | sort -u); do image node $i; done
    '';
  };
in
{
  artifacts.cilium = release;
  manifest = pkgs.runCommand "cilium.yaml" { nativeBuildInputs = [ pkgs.kubernetes-helm ]; } ''
    ${render (lib.recursiveUpdate defaults values) "${release}/chart.tgz"} > $out
  '';
}
