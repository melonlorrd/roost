{ download, classConfig
, version ? "2.4.4", runc ? "1.6.1", cniPlugins ? "1.10.0", crictl ? "1.37.0"
, hash ? "sha256-WSk6YfkckJ3Q1WzVplEfaPNlucg1JYDGoPhwIXKO/lk=", ... }:
{
  service = "containerd";
  scope = "cri-containerd";
  socket = "unix:///run/containerd/containerd.sock";
  importImage = "ctr -n k8s.io images import";

  artifacts.containerd = download {
    name = "containerd-${version}-runc-${runc}-cni-${cniPlugins}-crictl-${crictl}";
    inherit hash;
    script = ''
      github=https://github.com
      fetch $github/containerd/containerd/releases/download/v${version}/containerd-static-${version}-linux-arm64.tar.gz | tar xz -C $out
      fetch $github/opencontainers/runc/releases/download/v${runc}/runc.arm64 > $out/bin/runc
      fetch $github/kubernetes-sigs/cri-tools/releases/download/v${crictl}/crictl-v${crictl}-linux-arm64.tar.gz | tar xz -C $out/bin
      mkdir $out/cni
      fetch $github/containernetworking/plugins/releases/download/v${cniPlugins}/cni-plugins-linux-arm64-v${cniPlugins}.tgz | tar xz -C $out/cni
      chmod +x $out/bin/*
    '';
  };

  write_files = [
    {
      path = "/etc/containerd/config.toml";
      content = ''
        version = 3

        [plugins.'io.containerd.cri.v1.images'.pinned_images]
        sandbox = 'registry.k8s.io/pause:roost'

        [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc]
        runtime_type = 'io.containerd.runc.v2'
        options.SystemdCgroup = true
      '' + classConfig;
    }
    {
      path = "/etc/systemd/system/containerd.service";
      content = ''
        [Unit]
        Description=containerd
        After=network-online.target
        Wants=network-online.target
        RequiresMountsFor=/opt/roost/containerd

        [Service]
        Type=notify
        ExecStart=/usr/local/bin/containerd
        Delegate=yes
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
