{
  inputs.roost.url = "github:melonlorrd/roost";

  outputs = { roost, ... }: roost.lib.mkProject {
    fleets.k3s = {
      blueprints = [ "k3s" ];
      # The server keeps the cluster on its data disk, so it survives a rebuild.
      roles.server.data.size = 10;
      roles.agent = { count = 2; memory = 1024; };
    };
  };
}
