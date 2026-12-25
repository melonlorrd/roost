{
  inputs.roost.url = "github:melonlorrd/roost";
  inputs.nixpkgs.follows = "roost/nixpkgs";

  outputs = { nixpkgs, roost, ... }:
    let pkgs = nixpkgs.legacyPackages.aarch64-darwin; in
    {
      packages.aarch64-darwin.e2e = roost.lib.mkTest {
        name = "e2e";
        project.fleets.k3s = {
          blueprints = [ "k3s" ];
          roles.server = { };
          roles.agent.memory = 1024;
        };
        hostPackages = [ pkgs.kubectl ];
        testScript = builtins.readFile ./test.py;
      };
    };
}
