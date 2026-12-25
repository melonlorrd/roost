# Any other attribute of a VM, fleet or role is a blueprint's settings (e.g. `hello.greeting`), checked in
# topology.nix.
{ lib, images, ... }:
let
  inherit (lib) mkOption types;
  opt = type: default: description: mkOption { inherit type default description; };
  absolutePath = types.strMatching "/[^,[:space:]]*";

  dataType = types.submodule {
    options = {
      size = opt (types.ints.between 0 8192) 0 "Data disk size in GiB. Survives `rebuild`. 0 = no data disk.";
      mount = opt absolutePath "/data" "Mount point of the data disk.";
    };
  };

  mountType = types.submodule {
    options = {
      tag = mkOption { type = types.strMatching "[A-Za-z0-9_.-]{1,36}"; description = "virtiofs tag, unique per VM."; };
      source = mkOption { type = types.str; description = "Folder on the Mac: absolute, ~/..., or relative to the project folder."; };
      target = mkOption { type = absolutePath; description = "Mount point in the guest."; };
    };
  };

  # In a role every option may be null, which means "use the fleet's value".
  nodeOptions = role:
    let nodeOpt = type: default: if role then opt (types.nullOr type) null else opt type default; in
    {
      cpus = nodeOpt types.ints.positive 2 "Virtual CPUs.";
      memory = nodeOpt (types.ints.between 768 61440) 2048 "Memory in MiB. Ubuntu does not boot with 512; libkrun allows at most 61440.";
      disk = nodeOpt (types.ints.between 4 8192) 20 "OS disk size in GiB. Sparse; can grow but not shrink.";
      mtu = nodeOpt (types.ints.between 1280 1500) 1280 "MTU of the NAT interface. Larger packets can be dropped silently by macOS NAT.";
      snapshot = nodeOpt (types.nullOr (types.strMatching "20[0-9]{6}T[0-9]{6}Z")) images.snapshot "Date of the Ubuntu packages to install, as in \"20261223T000000Z\". null = always the newest.";
      data = nodeOpt dataType { } "Data disk.";
      mounts = nodeOpt (types.listOf mountType) [ ] "Folders shared from the Mac.";
      cloudInit = opt (types.attrsOf types.anything) { } "Extra cloud-config, merged last: lists are appended, attribute sets merged.";
      blueprints = opt (types.listOf types.str) [ ] "Blueprints to apply, in order. A role's are added to its fleet's.";
    };

  submodule = options: types.submodule { freeformType = types.attrsOf types.anything; inherit options; };
  count = opt (types.ints.between 1 64) 1;

  vmType = submodule (nodeOptions false // {
    ip = opt (types.nullOr types.str) null "Static NAT address, 192.168.77.100 to .254. null = DHCP.";
  });
  roleType = submodule (nodeOptions true // {
    count = count "Number of nodes with this role.";
  });
  fleetType = submodule (nodeOptions false // {
    count = opt (types.nullOr (types.ints.between 1 64)) null "Number of nodes, for a fleet without roles. They are named <fleet>-1, <fleet>-2...";
    roles = opt (types.attrsOf roleType) { } "Groups of nodes, named <fleet>-<role>-1, <fleet>-<role>-2...";
  });
in
{
  options = {
    vms = opt (types.attrsOf vmType) { } "Virtual machines, by name.";
    fleets = opt (types.attrsOf fleetType) { } "Groups of VMs that share a private network, by name.";
    blueprints = opt (types.attrsOf types.raw) { } "Blueprints this project defines, by name. The same name replaces a built-in one.";
  };
}
