# nixpkgs builds krunkit with libkrun 1.19.4, and Vulkan in Ubuntu guests needs at least 1.19.7.
{ pkgs }:
let
  version = "1.19.8";
  src = pkgs.fetchFromGitHub {
    owner = "libkrun";
    repo = "libkrun";
    tag = "v${version}";
    hash = "sha256-JcMkgtoNlY2cK32ZjlyGCne2gIWXTSqQSEiOadUSd4E=";
  };
in
pkgs.krunkit.override {
  libkrun-efi = pkgs.libkrun-efi.overrideAttrs {
    inherit version src;
    cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
      inherit src;
      hash = "sha256-FrHkBeTO1RL/hRT0H6okuGdbGiGNljwUOepBsQvrEug=";
    };
  };
}
