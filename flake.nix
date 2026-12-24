{
  description = "roost: declarative Linux VMs on Apple Silicon Macs (krunkit + cloud-init)";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      pkgs = nixpkgs.legacyPackages.aarch64-darwin;

      # python3Minimal: the full python3 pulls in ~1.4 GiB of Apple SDK + LLVM
      roost = pkgs.writeShellScriptBin "roost" ''
        export ROOST_SELF=${self} PATH=${pkgs.lib.makeBinPath [ pkgs.qemu-utils pkgs.xorriso ]}:$PATH
        exec ${pkgs.python3Minimal}/bin/python3 -I ${./scripts/roost.py} "$@"
      '';

      mkProject = import ./lib { inherit nixpkgs roost; };
    in
    mkProject ./examples // { lib = { inherit mkProject; }; };
}
