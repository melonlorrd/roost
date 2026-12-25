# Devices that pods can request but that can't compute: each is a copy of /dev/null.
{ lib, download, count, resource, ... }@args:
import ../device-plugin.nix ({
  inherit lib download resource;
  devices.paths = [{ path = "/dev/fake-gpu*"; }];
  prepare = "for i in $(seq 0 ${toString (count - 1)}); do [ -e /dev/fake-gpu$i ] || mknod -m 666 /dev/fake-gpu$i c 1 3; done";
} // builtins.intersectAttrs { version = null; hash = null; } args)
