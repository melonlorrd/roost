# Any other attribute of a VM is a blueprint's settings (e.g. `hello.greeting`), checked in topology.nix.
{ lib, ... }:
let
  inherit (lib) mkOption types;
  opt = type: default: description: mkOption { inherit type default description; };
  absolutePath = types.strMatching "/[^,[:space:]]*";

  mountType = types.submodule {
    options = {
      tag = mkOption { type = types.strMatching "[A-Za-z0-9_.-]{1,36}"; description = "virtiofs tag, unique per VM."; };
      source = mkOption { type = types.str; description = "Folder on the Mac: absolute, ~/..., or relative to the project folder."; };
      target = mkOption { type = absolutePath; description = "Mount point in the guest."; };
    };
  };

  vmType = types.submodule {
    freeformType = types.attrsOf types.anything;
    options = {
      cpus = opt types.ints.positive 2 "Virtual CPUs.";
      memory = opt (types.ints.between 256 61440) 2048 "Memory in MiB. libkrun allows at most 61440.";
      disk = opt (types.ints.between 4 8192) 20 "OS disk size in GiB. Sparse; can grow but not shrink.";
      mtu = opt (types.ints.between 1280 1500) 1280 "MTU of the NAT interface. Larger packets can be dropped silently by macOS NAT.";
      ip = opt (types.nullOr types.str) null "Static NAT address, 192.168.77.100 to .254. null = DHCP.";
      data = {
        size = opt (types.ints.between 0 8192) 0 "Data disk size in GiB. Survives `rebuild`. 0 = no data disk.";
        mount = opt absolutePath "/data" "Mount point of the data disk.";
      };
      mounts = opt (types.listOf mountType) [ ] "Folders shared from the Mac.";
      cloudInit = opt (types.attrsOf types.anything) { } "Extra cloud-config, merged last: lists are appended, attribute sets merged.";
      blueprints = opt (types.listOf types.str) [ ] "Blueprints applied to this VM, in order.";
    };
  };
in
{
  options = {
    vms = opt (types.attrsOf vmType) { } "Virtual machines, by name.";
    blueprints = opt (types.attrsOf types.raw) { } "Blueprints this project defines, by name.";
  };
}
