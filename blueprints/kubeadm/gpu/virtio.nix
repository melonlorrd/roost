# The Mac's GPU, through Vulkan. A Mac has only one, so `count` pods share it.
{ lib, pkgs, download, count, resource, ... }@args:
let
  util = import ../../../lib/util.nix { inherit lib; };
  driver = (import ../../gpu.nix { inherit lib pkgs; }).config { };
in
util.mergeCloudConfig driver (import ../device-plugin.nix ({
  inherit lib download resource;
  devices = { inherit count; paths = [{ path = "/dev/dri/renderD128"; }]; };
} // builtins.intersectAttrs { version = null; hash = null; } args))
