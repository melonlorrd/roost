{ nixpkgs, roost }:
project:
let
  system = "aarch64-darwin";
  pkgs = nixpkgs.legacyPackages.${system};
  inherit (nixpkgs) lib;

  eval = lib.evalModules { modules = [ ./options.nix project ]; };
  topo = import ./topology.nix { inherit lib pkgs eval; };
  nodes = lib.mapAttrs (_: node: import ./node.nix { inherit lib pkgs node; }) topo.nodes;

  roostInfo.nodes = lib.mapAttrs
    # deepSeq: a wrong blueprint setting fails on every command, not only on `up`
    (_: n: builtins.deepSeq n.settings { inherit (n) cpus memory ip; })
    topo.nodes;
in
{
  packages.${system} = { default = roost; inherit roost; };
  legacyPackages.${system} = { inherit nodes roostInfo; };
  devShells.${system}.default = pkgs.mkShellNoCC { packages = [ roost ]; };
}
