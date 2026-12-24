{ download, version ? "20261221.0", hash ? "sha256-1IbxvOxs1pUQBQ6qC9ayg96Unie9wqs3sd95SnNGZfY=", ... }:
{
  artifacts.gvisor = download {
    name = "gvisor-${version}";
    inherit hash;
    script = ''
      fetch https://storage.googleapis.com/gvisor/releases/release/${version}/aarch64/gvisor.tar.zstd | zstd -d | tar x -C $out/bin
    '';
  };

  write_files = [
    { path = "/etc/containerd/runsc.toml"; content = "[runsc_config]\nsystemd-cgroup = \"true\"\n"; }
    # gVisor runs a pod's containers in its sandbox container, which CRI-O leaves out by default.
    { path = "/etc/crio/crio.conf.d/gvisor.conf"; content = "[crio.runtime]\ndrop_infra_ctr = false\n"; }
    {
      path = "/usr/local/bin/runsc-crio";
      permissions = "0755";
      content = ''
        #!/bin/bash
        # CRI-O creates a UTS namespace for each pod, which gVisor otherwise rejects.
        runsc=(/opt/roost/gvisor/bin/runsc --uts-namespace-policy=ignore "$@")
        # A process that `start` leaves behind holds on to its output, and CRI-O would wait for that to close.
        [[ " $* " != *" start "* ]] || exec systemd-cat -t runsc "''${runsc[@]}"
        exec "''${runsc[@]}"
      '';
    }
  ];

  containerd = ''
    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.gvisor]
    runtime_type = 'io.containerd.runsc.v1'
    options.TypeUrl = 'io.containerd.runsc.v1.options'
    options.ConfigPath = '/etc/containerd/runsc.toml'
  '';
  crio = ''
    [crio.runtime.runtimes.gvisor]
    runtime_path = "/usr/local/bin/runsc-crio"
    runtime_root = "/run/runsc"
    monitor_path = "/opt/roost/crio/bin/conmon"
  '';
}
