{ nixpkgs, roost }:
project:
let
  system = "aarch64-darwin";
  pkgs = nixpkgs.legacyPackages.${system};
  inherit (nixpkgs) lib;

  builtinBlueprints = lib.mapAttrs'
    (file: _: lib.nameValuePair (lib.removeSuffix ".nix" file) (import ../blueprints/${file}))
    (builtins.readDir ../blueprints);

  eval = lib.evalModules {
    specialArgs.images = import ../images.nix { inherit pkgs; };
    modules = [ ./options.nix project ];
  };
  topo = import ./topology.nix { inherit lib pkgs eval builtinBlueprints; };
  nodes = lib.mapAttrs (_: node: import ./node.nix { inherit lib pkgs node; fleet = topo.fleetOf node; }) topo.nodes;

  roostInfo = {
    nodes = lib.mapAttrs
      # deepSeq: a wrong blueprint setting fails on every command, not only on `up`
      (_: n: builtins.deepSeq n.settings { inherit (n) cpus memory ip privateIp; })
      topo.nodes;
    fleets = lib.mapAttrs (_: map (n: n.name)) topo.fleets;
  };
in
{
  packages.${system} = { default = roost; inherit roost; };
  legacyPackages.${system} = { inherit nodes roostInfo; };
  devShells.${system}.default = pkgs.mkShellNoCC { packages = [ roost ]; };
}
