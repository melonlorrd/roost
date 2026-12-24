# roost

Declarative Linux VMs on Apple Silicon Macs. You describe a VM in Nix; [krunkit](https://github.com/libkrun/krunkit) runs it. No root, no daemon, nothing installed globally.

Needs macOS 26 or later and Nix. Guests run Ubuntu 26.04. Fleets, built-in blueprints and tests are not there yet: see the build order in [AGENTS.md](AGENTS.md).

## Quick start

```nix
# flake.nix
{
  inputs.roost.url = "github:melonlorrd/roost";

  outputs = { roost, ... }: roost.lib.mkProject {
    vms.dev = {
      cpus = 4;
      memory = 4096;                # MiB
      data.size = 20;               # GiB, mounted at /data
      mounts = [{ tag = "project"; source = "."; target = "/mnt/project"; }];
      cloudInit.packages = [ "build-essential" ];
    };
  };
}
```

```sh
nix develop
roost dev up          # returns when the VM is ready
roost dev ssh
roost dev ssh -- uname -a
roost dev stop
roost dev rebuild     # fresh OS, same /data
roost dev destroy     # keeps the data disk; --data deletes it too
```

`roost help` lists every command, and `roost dev show` prints exactly what will run.

Without a flake, put just the project (`{ vms.dev = { ... }; }`) in `roost.nix`. In a flake that already has outputs, merge the two:

```nix
nixpkgs.lib.recursiveUpdate (roost.lib.mkProject { ... }) { packages.aarch64-darwin.mine = ...; }
```

## VM options

| Option | Default | |
|---|---|---|
| `cpus` | `2` | |
| `memory` | `2048` | MiB, at most 61440 |
| `disk` | `20` | OS disk in GiB. Can grow, not shrink |
| `data.size`, `data.mount` | `0`, `"/data"` | Data disk in GiB, kept by `rebuild` |
| `mounts` | `[ ]` | Mac folders to share: `tag`, `source`, `target` |
| `ip` | `null` | DHCP, or a static 192.168.77.100 to .254 |
| `cloudInit` | `{ }` | Extra [cloud-config](https://cloudinit.readthedocs.io/en/latest/reference/examples.html), merged last |
| `blueprints` | `[ ]` | Blueprints to apply |
| `mtu` | `1280` | |

A changed config is applied by `stop` and `up`; `rebuild` gives a clean result.

## Blueprints

A blueprint is a reusable piece of setup with typed settings and a `ready` check that `up` waits for. [examples/hello.nix](examples/hello.nix) is a complete one, used like this:

```nix
{
  blueprints.hello = import ./hello.nix;
  vms.web = { blueprints = [ "hello" ]; hello.greeting = "hi"; };
}
```

## Where things live

Disks, logs and the SSH key are in `~/.local/share/roost` (or `$ROOST_HOME`). Your Mac user name becomes the guest user. VM names are shared by all projects on the Mac, and roost refuses to touch another project's VM.
