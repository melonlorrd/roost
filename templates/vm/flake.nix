{
  inputs.roost.url = "github:melonlorrd/roost";

  outputs = { roost, ... }: roost.lib.mkProject {
    vms.dev = {
      cpus = 4;
      memory = 4096;
      data.size = 20;
      mounts = [{ tag = "project"; source = "."; target = "/mnt/project"; }];
      cloudInit.packages = [ "build-essential" ];
      snapshot = null; # always the newest Ubuntu packages
    };
  };
}
