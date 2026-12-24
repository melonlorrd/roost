{ download, version ? "1.32", hash ? "sha256-BaGOmMAdihhKB7zBqgwXi0XWl+PtP2WRwLQ8j47dCTk=", ... }:
{
  artifacts.crun = download {
    name = "crun-${version}";
    inherit hash;
    script = ''
      fetch https://github.com/containers/crun/releases/download/${version}/crun-${version}-linux-arm64 > $out/bin/crun
      chmod +x $out/bin/crun
    '';
  };

  containerd = ''
    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.crun]
    runtime_type = 'io.containerd.runc.v2'
    options.BinaryName = '/opt/roost/crun/bin/crun'
    options.SystemdCgroup = true
  '';
  # CRI-O's own default is a runtime of this name.
  crio = "";
}
