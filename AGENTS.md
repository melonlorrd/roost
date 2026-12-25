# AGENTS.md

roost runs declarative Linux VMs and small clusters on Apple Silicon Macs. Nix describes them and [krunkit](https://github.com/libkrun/krunkit) (libkrun on Hypervisor.framework) runs them. [README.md](README.md) covers how to use it; this file is for people and agents who work on it.

There are two use cases, and both matter equally. The first is an everyday Linux VM that lives for a long time. The second is Linux end-to-end tests for other projects: a project adds roost to its flake, declares the VMs it needs, and gets a command that boots them, runs a test and cleans up. Those tests belong to the projects that use roost. roost itself provides the library and the driver.

## Fixed decisions

Ask before changing any of these.

- The host is `aarch64-darwin` on macOS 26 or later. The only guest is the aarch64 Ubuntu 26.04 LTS cloud image, so there is no `os` option.
- krunkit is the only hypervisor, without a backend abstraction.
- Networking uses `vmnet-helper`, which needs no root on macOS 26, and not gvproxy.
- No root, no daemon, and nothing installed globally.
- The CLI is `roost`, the project file `roost.nix`, variables start with `ROOST_`, and state is in `~/.local/share/roost`.
- Tests are a Python `testScript` in the style of NixOS VM tests, exposed as `lib.mkTest`.
- Nix does pinning, evaluation and rendering. Python does processes, disks and waiting, with only the standard library, on `python3Minimal`.

roost started from [vfkit-nix](https://github.com/melonlorrd/vfkit-nix), the same idea on vfkit. Never touch `~/.local/share/vfkit-nix` or a running vfkit process, because they hold real VMs and data.

## How it works

Nix turns a project into one folder of plain files per VM. `roost up` fills in what only the Mac knows, prepares the disks and starts the VM.

```mermaid
flowchart LR
  project["flake.nix or roost.nix"] --> options["options.nix<br/>schema"]
  options --> topology["topology.nix<br/>names, addresses, settings"]
  topology --> node["node.nix<br/>base + blueprints + cloudInit"]
  node --> store["store folder<br/>cloud-init, bin/run, node.json"]
  store --> up["roost.py<br/>disks, seed ISO, switch"]
  up --> vm["vmnet-run<br/>krunkit + vmnet-helper"]
```

| Path | Contents |
|---|---|
| `flake.nix` | the `roost` package, `lib.mkProject`, `lib.mkTest`, later templates |
| `images.nix` | the pinned Ubuntu image |
| `krunkit.nix` | krunkit with a newer libkrun than nixpkgs gives it |
| `lib/` | the steps above, `default.nix` (`mkProject`), `test.nix` (`mkTest`) and `util.nix` (merging cloud-config) |
| `blueprints/` | built-in blueprints, one file or folder each, found by name |
| `scripts/roost.py` | the CLI and VM lifecycle |
| `scripts/roost_test.py` | the test driver, which imports `roost.py` |
| `scripts/roost-switch.py` | the Ethernet switch behind private networks |
| `examples/` | this repo's own project |
| `tests/` | tests of the blueprints, built with `mkTest` |

`roost.py` passes its state folder and project around in one `ctx` value instead of module globals, so that the test driver can import it and never has to duplicate it. A comment in `roost.py` lists what `ctx` holds.

`mkProject` returns `devShells`, `packages.roost` and `legacyPackages.{nodes,roostInfo}`. `up` returns only when SSH, cloud-init and every blueprint check have succeeded.

## Rules

### Networking

The NAT subnet is `192.168.77.0/24`, given to vmnet-helper explicitly; vfkit uses `192.168.64.0/24`. DHCP hands out `.2` to `.99` and static addresses start at `.100`. Pass `--enable-isolation`, so VMs only reach each other over the private network. The NAT interface has an MTU of 1280, because macOS NAT can silently drop larger packets.

Guests send their MAC as the DHCP client ID (netplan `dhcp-identifier: mac`). Never look up a lease by hostname, since two test runs have the same hostnames. A lease can also be stale, so check the guest's MAC before trusting an address.

A fleet's private network is a switch process on the Mac. It starts with the first VM and stops with the last. krunkit doesn't reconnect to a new switch, so never replace one while VMs are attached. Each role has its own address block, `10.100.<role>.11` and up, so scaling one role never renumbers another. In the guest the interface is called `private`.

Always use `/usr/bin/ssh`, because macOS Local Network privacy can block Nix-built programs from reaching VMs. A kubeconfig sets `tls-server-name` to the VM's name. Never put a NAT address in a certificate, because DHCP can change it.

macOS limits socket paths to 104 bytes. Keep them short and fail with a clear message.

### Disks and state

Base images are converted to raw once, on the same APFS volume as the VM disks, and cloned with `cp -c`. `/nix` is a separate volume, so clones from it don't work. A data disk is formatted only if it is completely blank, and never otherwise.

VM names are unique per Mac. Each VM's folder records its project, and other projects refuse to touch it.

VMs must never outlive a `stop`, `kill` or `destroy`. `vmnet-run` can't clean up if it is itself killed with SIGKILL, so signal the whole process group.

### Restarts

A guest can't reboot itself, because krunkit exits instead. If setup needs a restart, for example for a new kernel, it creates `/run/roost-restart`. `up` then restarts the VM once cloud-init is done. The file is gone after that, since `/run` is empty at boot. A service that shouldn't start before the restart needs `ConditionPathExists=!/run/roost-restart`.

### Clock

A VM's clock stands still while the Mac sleeps, but its hardware clock doesn't. The service `roost-clock` compares the two every 5 seconds and moves the system clock forward if it is behind. Ubuntu also copies the system clock to the hardware clock every 11 minutes. If that happens just after the Mac wakes up, both are wrong, and `makestep 1 -1` lets chrony correct them from the internet.

### Nix

Nothing specific to a user goes in the Nix store. The user name, SSH key and MACs are placeholders that `roost up` fills in, which also lets one build serve many test runs. Pin every download by hash and use dated image URLs. Mistakes in a project must fail before boot, with a message that names the VM and the option.

Don't add a third-party package repository to the guest without asking.

### Blueprints

A blueprint is one Nix file:

```nix
{ lib, pkgs }: {
  settings = { greeting = lib.mkOption { ... }; };
  config = { node, fleet, settings }: { ... };
}
```

`config` returns cloud-config, plus any of these keys:

| Key | Meaning |
|---|---|
| `ready` | commands that must succeed as root before the VM counts as ready. They can't depend on other VMs |
| `fleetReady` | the same, but run once every VM of the fleet is ready, for example to check that all nodes joined |
| `artifacts` | folders shared read-only at `/opt/roost/<name>` |
| `kubeconfig` | path of a kubeconfig in the guest |
| `notes` | text printed after `up` |

A project adds its own under `blueprints.<name>`, which also replaces a built-in one of that name. A role's blueprints are added to its fleet's. Use `node.addr` to refer to another node: it is the private address in a fleet and the static address, or null, for a single VM.

### kubeadm

[README.md](README.md#kubeadm) describes the settings. The core, `blueprints/kubeadm/default.nix`, must not know any runtime, runtime class, CNI or GPU type by name. Each is a file in the folder `runtime`, `runtimeClass`, `cni` or `gpu`, and a project adds its own with `kubeadm.components.<folder>.<name>`. Such a file is a function that gets `lib`, `pkgs`, `node`, `kubernetesVersion`, `download` and what the project sets in `componentArgs.<name>`. It returns cloud-config, `artifacts`, and these keys:

| Kind | Keys |
|---|---|
| `runtime` | `service`; `socket`; `scope`, the prefix of its systemd scopes; `importImage`, a command that takes a tar file. It gets `classConfig`, which belongs in its configuration. It needs an artifact of its own name that contains the folder `cni` with the standard CNI plugins |
| `runtimeClass` | one key for each runtime it supports, such as `containerd`, with the text to add to that runtime's configuration |
| `cni` | `manifest`, a file to apply, or null. It gets `podSubnet` |
| `gpu` | `ready`, as in a blueprint. It gets `count` and `resource`, and must offer that many devices of that name. The cluster is ready once it does |

`download` puts several files under one hash. Container images belong there too, in `images/node` or `images/control`, so that nodes pull nothing while they set up. Programs in an artifact's `bin` are linked into the guest's `PATH`.

```mermaid
flowchart LR
  images["import images"] --> done{"set up before?"}
  done -->|"no, first control plane"| init["kubeadm init,<br/>CNI, runtime classes"] --> kubelet["start kubelet"]
  done -->|"no, other nodes"| join["kubeadm join,<br/>retried until it works"] --> kubelet
  done -->|yes| kubelet
```

- kubeadm's default service range contains the private network, `10.100.0.0/16`, and so does Cilium's default pod range. Keep new ranges clear of it.
- The API's name, `<fleet>-api`, is in `/etc/hosts` with the address of every control plane. Programs try them in order, so no load balancer is needed.
- `/etc/kubernetes`, `/var/lib/etcd` and `/var/lib/kubelet` are bind mounts from the data disk if there is one, which makes a rebuild look like a restart.
- Containers get 10 seconds to stop at shutdown. The API server would otherwise take longer than `roost stop` waits.
- CRI-O can't import images, so its bundle includes Ubuntu's `skopeo`.
- gVisor on CRI-O runs `runsc` through a small wrapper. Its containerd shim, which gVisor's guide suggests, doesn't work with CRI-O 1.37.5: gVisor 20261214.0 and 20261221.0 speak a newer version of the protocol, and 20261123.0 rejects CRI-O's UTS namespaces.
- Both GPU types use `device-plugin.nix`, which runs [generic-device-plugin](https://github.com/squat/generic-device-plugin). It can offer any device file. It is a systemd service and not a DaemonSet, because the count can differ per role, and it restarts with the kubelet, which forgets its plugins.
- The default Kubernetes version has to be one that CRI-O has released too.

Kata Containers could be the next runtime class. It needs `--nested`.

### Tests

[README.md](README.md#tests) describes `mkTest`. It evaluates the project like `mkProject`, with static addresses removed because two runs at once can't share one, and passes the built VMs to the driver.

```mermaid
flowchart LR
  claim["new run folder<br/>and MACs"] --> script["testScript"]
  script -->|passed| clean["power off,<br/>delete everything"]
  script -->|failed| logs["save logs"] --> cleanlogs["power off,<br/>delete all but logs"]
  script -->|"Ctrl-C, SIGTERM, SIGHUP"| clean
  script -->|"--keep, passed or failed"| keep["leave the VMs up"]
```

Each run has its own state folder, `~/.local/share/roost/r/<id>/`, and its own switches, and shares only the base images and the SSH key. Its MACs come from numbered slots that later runs reuse, because the DHCP range has 98 addresses and leases last an hour. `run.json` records a run's slots until it is cleaned up.

The driver locks its run folder for as long as it lives. A folder that isn't locked is a leftover, for example of a driver that was killed or of `--keep`, and `roost runs clean` deletes it.

`forward()` and `kubeconfig()` tunnel through `ssh -L` to `127.0.0.1`, because Local Network privacy may block the project's own programs. A tunnel ends when its input closes, so it can't outlive the driver.

Cleanup first waits for VMs that are still booting in other threads, and no new ones start after that. During cleanup, signals go to a handler that does nothing. Don't use `SIG_IGN` there: child processes inherit it, and a switch that started at that moment would then ignore its own SIGTERM.

Running these tests inside `nix flake check` is out of scope: the build user would need vmnet and internet access, which is unproven.

## krunkit facts

These come from the source of krunkit 1.3.2 and libkrun 1.19.8, the docs of vmnet-helper 0.12.0, and testing on macOS 27.3.1. Check them again when versions change.

- krunkit has no NAT of its own. `vmnet-run -- krunkit ...` passes the network as file descriptor 4: `--device virtio-net,type=unixgram,fd=4,mac=...`.
- For the private network use `type=unixgram,path=<socket>`. `unixSocketPath=` turns on offloading, which a simple switch can't handle.
- There is no `--cloud-init` flag. Attach an ISO with the volume name `cidata`, made with `xorriso`. macOS's own `hdiutil makehybrid` failed with "Operation not permitted" and left a broken file behind.
- Disks have no ID, and guest names follow the order on the command line: root is `/dev/vda`, data `/dev/vdb`, and the seed ISO comes last. Always give `format=raw`.
- When a guest discards the end of a disk, libkrun cuts the file short. Restore its size before every boot.
- libkrun leaves `$TMPDIR/krun-net-<pid>-<n>.sock` behind for each `path=` network.
- The REST API treats `Stop` and `HardStop` the same, so shut down with `systemctl poweroff` over SSH.
- Ubuntu doesn't log to krunkit's console by default. `console=hvc0` works from the second boot, so the first boot copies its journal to `/dev/hvc0`.
- Memory is limited to 61440 MiB. Ubuntu doesn't boot with 512 MiB. `--nested` needs an M3 or newer.
- The virtio GPU is always on. Vulkan (Venus) shares memory with the Mac, which maps it in units of 16 KiB, while the guest has 4 KiB pages. libkrun tells the guest since 1.19.7, Linux understands it since 7.2, and Mesa 26.2.4 uses it. With anything older, Vulkan can't start.
- Ubuntu's 64 KiB kernel doesn't boot.
- The hardware clock counts on while the Mac sleeps. It can be set from the guest.

## Build order

Finish and verify each phase before starting the next.

1. Single VMs: done.
2. Fleets, the private network, and the k3s, etcd, Valkey and OpenSearch blueprints: done.
3. `mkTest`, with the driver, isolation between runs, tunnels and cleanup: done.
4. kubeadm, with both runtimes, gVisor and crun, all CNIs, certificate rotation and several control planes: done.
5. GPU: simulated GPUs in kubeadm: done. The Mac's GPU through Vulkan, as the blueprint `gpu` and the GPU type `virtio`: done.
6. Docs: a testing guide, a blueprint guide, and templates for a VM, k3s and a test.

## Verifying work

New files must be added with `git add` before the flake can see them. Start with `nix flake check --no-build`, then test on real VMs, with `ROOST_HOME` set to a temporary folder:

- For a VM: `up`, `ssh`, `stop`, `up`, `rebuild` (a file in `/data` survives) and `destroy --data`.
- For a fleet: `up`, the service itself from the Mac, a restart of the whole fleet, and `rebuild` of a single node.
- For `mkTest`, from a separate flake: a pass exits with 0, a failed assertion exits with 1 and saves logs, Ctrl-C leaves nothing running at any moment, also in the first second while VMs are booting, two runs at once both pass, and `--keep` works.
- For kubeadm: `nix run .#tests.kubeadm-<name>`, with the names in `tests/kubeadm.nix`. A new option comes with a test.
- For the GPU and the clock: `nix run .#tests.gpu` and `nix run .#tests.clock`.

Afterwards look for leftovers with `pgrep -fl 'krunkit|vmnet-|roost-switch'`, and only kill processes that you started. Independent checks can run in parallel, but add up the guests' memory first. Report what you actually ran, and say so if something failed or was skipped.

## Working style

Prefer the smallest thing that works. Add options and abstractions, such as classes in Python, only when something needs them now. Write code that a reviewer can read without help, and comment only on reasons that the code can't show.

Write docs in short, plain paragraphs, with lists and tables where they help. Avoid bold text, and draw diagrams with mermaid. Update the docs in the same change as the behaviour.

Ask before deleting VM state or data disks that you didn't create. Commit or push only when asked, with a one-line message and no co-author line.
