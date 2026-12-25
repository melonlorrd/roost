{
  description = "roost: declarative Linux VMs on Apple Silicon Macs (krunkit + cloud-init)";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      pkgs = nixpkgs.legacyPackages.aarch64-darwin;

      # python3Minimal: the full python3 pulls in ~1.4 GiB of Apple SDK + LLVM
      python = lib.getExe pkgs.python3Minimal;
      tools = [ pkgs.qemu-utils pkgs.xorriso ];

      roost = pkgs.writeShellScriptBin "roost" ''
        export ROOST_SELF=${self} PATH=${lib.makeBinPath tools}:$PATH
        exec ${python} -I ${./scripts}/roost.py "$@"
      '';

      mkProject = import ./lib { inherit nixpkgs roost; };
      mkTest = import ./lib/test.nix { inherit lib pkgs roost mkProject python tools; };
    in
    lib.recursiveUpdate (mkProject ./examples) {
      lib = { inherit mkProject mkTest; };
      legacyPackages.aarch64-darwin.tests =
        import ./tests/vm.nix { inherit mkTest; } // import ./tests/kubeadm.nix { inherit lib pkgs mkTest; };
    };
}
