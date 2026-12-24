# Devices that pods can request but that can't compute: each is a copy of /dev/null.
{ lib, download, count, resource
, version ? "0.3.0", hash ? "sha256-ZOUkzXyVT1uv8DF8wrRmi6Z6FQH7oEA6w0frM0FTm4s=", ... }:
let
  name = lib.splitString "/" resource;
  device = builtins.toJSON { name = lib.last name; groups = [{ paths = [{ path = "/dev/fake-gpu*"; }]; }]; };
in
{
  artifacts.device-plugin = download {
    name = "generic-device-plugin-${version}";
    inherit hash;
    script = ''
      skopeo --insecure-policy --override-os linux --override-arch arm64 --tmpdir "$TMPDIR" \
        copy -q docker://ghcr.io/squat/generic-device-plugin:${version} docker-archive:image.tar
      tar xf image.tar
      for layer in $(tar xOf image.tar manifest.json | grep -oE '[0-9a-f]{64}\.tar'); do tar xf $layer -C $out/bin; done
    '';
  };

  write_files = [{
    path = "/etc/systemd/system/fake-gpu.service";
    content = ''
      [Unit]
      Description=Offer simulated GPUs to Kubernetes
      After=kubelet.service
      PartOf=kubelet.service
      RequiresMountsFor=/opt/roost/device-plugin

      [Service]
      ExecStartPre=/bin/sh -c 'for i in $(seq 0 ${toString (count - 1)}); do [ -e /dev/fake-gpu$i ] || mknod -m 666 /dev/fake-gpu$i c 1 3; done'
      ExecStart=/opt/roost/device-plugin/bin/generic-device-plugin --listen 127.0.0.1:0 --domain ${builtins.head name} --device '${device}'
      Restart=always

      [Install]
      WantedBy=kubelet.service
    '';
  }];
  runcmd = [ "systemctl enable fake-gpu" ];
}
