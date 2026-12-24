{ lib, download, node, classConfig, kubernetesVersion
, version ? "1.37.5", skopeo ? "1.21.0~pre1-2build1"
, hash ? "sha256-b+Y0c7lhaqetyzBIi0yeRfbGmqRV1SGftND/J7RPlYc=", ... }:
let minor = lib.versions.majorMinor; in
assert lib.assertMsg (minor version == minor kubernetesVersion)
  "roost: ${node.name}: kubeadm: CRI-O ${version} doesn't match Kubernetes ${kubernetesVersion}: set `version` and `hash` in componentArgs.crio";
{
  service = "crio";
  scope = "crio";
  socket = "unix:///run/crio/crio.sock";
  importImage = "crio-import";

  # CRI-O can't import images itself, so Ubuntu's skopeo comes along. Its libraries are in the image.
  artifacts.crio = download {
    name = "crio-${version}-skopeo-${lib.replaceStrings [ "~" ] [ "-" ] skopeo}";
    inherit hash;
    script = ''
      fetch https://storage.googleapis.com/cri-o/artifacts/cri-o.arm64.v${version}.tar.gz | tar xz
      cp cri-o/bin/* $out/bin/
      cp -r cri-o/cni-plugins $out/cni
      fetch http://archive.ubuntu.com/ubuntu/pool/universe/s/skopeo/skopeo_${skopeo}_arm64.deb > skopeo.deb
      bsdtar xOf skopeo.deb data.tar.zst | zstd -d | tar x -C $out --strip-components=2 ./usr/bin/skopeo
    '';
  };

  write_files = [
    {
      path = "/usr/local/bin/crio-import";
      permissions = "0755";
      content = ''
        #!/bin/bash
        set -euo pipefail
        names=$(skopeo list-tags "docker-archive:$1" | jq -r '.Tags[]')
        for name in $names; do
          skopeo --insecure-policy copy -q "docker-archive:$1:$name" "containers-storage:$name"
        done
      '';
    }
    { path = "/etc/crio/policy.json"; content = builtins.toJSON { default = [{ type = "insecureAcceptAnything"; }]; } + "\n"; }
    { path = "/etc/containers/registries.conf.d/crio.conf"; content = "unqualified-search-registries = [\"docker.io\"]\n"; }
    {
      path = "/etc/crio/crio.conf";
      content = ''
        [crio.image]
        pause_image = "registry.k8s.io/pause:roost"
        signature_policy = "/etc/crio/policy.json"

        [crio.network]
        plugin_dirs = ["/opt/cni/bin"]

        [crio.runtime]
        default_runtime = "crun"
        pinns_path = "/opt/roost/crio/bin/pinns"

        [crio.runtime.runtimes.crun]
        runtime_path = "/opt/roost/crio/bin/crun"
        runtime_root = "/run/crun"
        monitor_path = "/opt/roost/crio/bin/conmon"
      '' + classConfig;
    }
    {
      path = "/etc/systemd/system/crio.service";
      content = ''
        [Unit]
        Description=CRI-O
        After=network-online.target
        Wants=network-online.target
        RequiresMountsFor=/opt/roost/crio

        [Service]
        Type=notify
        ExecStart=/usr/local/bin/crio
        KillMode=process
        Restart=always
        RestartSec=5
        LimitNOFILE=1048576
        TasksMax=infinity
        OOMScoreAdjust=-999

        [Install]
        WantedBy=multi-user.target
      '';
    }
  ];
}
