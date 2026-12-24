# AGENTS.md

## What roost is

roost runs declarative Linux VMs and small clusters on Apple Silicon Macs. Nix describes them and [krunkit](https://github.com/libkrun/krunkit) (libkrun on Hypervisor.framework) runs them.

Two use cases, both first-class:

1. **Everyday Linux VMs.** `nix develop`, `roost dev up`, `roost dev ssh`: a normal, long-lived VM.
2. **Linux end-to-end tests for other projects.** A project with a `flake.nix` adds roost as an input, declares the VMs it needs, and gets a command that boots them, runs a test and cleans up. Example: boot k3s, get a kubeconfig that works with `kubectl` on the Mac, run commands against it.

The tests in use case 2 belong to *consuming* projects. roost provides the library and the driver.

## Fixed decisions

Ask before changing any of these.

- Host: `aarch64-darwin`, macOS 26 or later. Guests: the aarch64 Ubuntu 26.04 LTS cloud image, and nothing else. There is no `os` option.
- krunkit is the only hypervisor. No backend abstraction.
- Networking uses `vmnet-helper` (no root on macOS 26+). Not gvproxy.
- No root, no daemon, nothing installed globally.
- CLI `roost`, project file `roost.nix`, variables `ROOST_*`, state in `~/.local/share/roost`.
- Tests are a Python `testScript`, in the style of NixOS VM tests, exposed as `lib.mkTest`.
- Nix does pinning, evaluation and rendering. Python does processes, disks and waiting, using only the standard library and running on `python3Minimal`.

## Reference code

<https://github.com/melonlorrd/vfkit-nix> is an earlier project with the same idea on vfkit. Borrow from it, don't modify it, and don't add compatibility with it.

- Mostly reusable: `lib/options.nix`, `lib/topology.nix`, `lib/util.nix`, `blueprints/`, `images.nix`, `scripts/vf-switch.py`.
- Reusable structure, different VM layer: `lib/node.nix`, `scripts/vf.py`.
- Rename everything on the way in: `/opt/vf` → `/opt/roost`, `/usr/local/lib/vf` → `/usr/local/lib/roost`, label `vfdata` → `roostdata`, `vfInfo` → `roostInfo`. No `vf` names remain.

Never touch `~/.local/share/vfkit-nix` or a running vfkit process: they hold real VMs and data.

## User-facing design

### Project

```nix
{
  inputs.roost.url = "github:melonlorrd/roost";

  outputs = { roost, ... }: roost.lib.mkProject {
    vms.dev = {
      memory = 4096;
      data.size = 20;
      mounts = [{ tag = "project"; source = "."; target = "/mnt/project"; }];
    };
    fleets.k3s = {
      blueprints = [ "k3s" ];
      roles.server.count = 1;
      roles.agent.count = 2;
    };
  };
}
```

`mkProject` returns `devShells`, `packages.roost` and `legacyPackages.{nodes,roostInfo}`. It must also fit inside an existing flake that has its own outputs, merged with `lib.recursiveUpdate`. `roost.nix` is the version without a flake.

### CLI

```
roost list
roost <node> up | ssh [-- cmd] | stop | kill | status | ip | console | show
roost <node> destroy [--data] | rebuild [--data] | kubeconfig
roost @<fleet> up | stop | kill | destroy | rebuild | status | ssh -- <cmd>
roost net [list | stop <network>]
roost runs [list | clean]          leftovers from test runs
```

`up` returns only when SSH, cloud-init and every blueprint `ready` check have succeeded. `rebuild` gives a fresh OS disk and keeps the data disk unless `--data` is passed.

### Tests in a consuming flake

```nix
packages.aarch64-darwin.e2e = roost.lib.mkTest {
  name = "myapp-e2e";
  project.fleets.k3s = {
    blueprints = [ "k3s" ];
    roles.server.count = 1;
    roles.agent.count = 1;
  };
  hostPackages = [ pkgs.kubectl ];     # tools for the Mac side
  testScript = ''
    start_all()
    env = {"KUBECONFIG": k3s_server_1.kubeconfig()}
    host.succeed("kubectl apply -f deploy/", env=env)
    host.wait_until_succeeds("kubectl rollout status deploy/myapp --timeout=5s", env=env)
    k3s_agent_1.succeed("systemctl is-active k3s-agent")
  '';
};
```

- `nix run .#e2e` exits 0 or 1. An existing suite plugs in with `host.succeed("go test ./e2e/...", env=env)`.
- Nodes (`-` becomes `_`): `start`, `stop`, `succeed`, `fail`, `execute`, `wait_until_succeeds`, `wait_for_unit`, `wait_for_open_port`, `copy_to`, `copy_from`, `forward(port)`, `kubeconfig()`.
- `host`: `succeed`, `fail`, `execute`, `wait_until_succeeds`, run in the directory `nix run` was called from.
- Globals: `start_all()`, `nodes`, `subtest(name)`.
- `--keep` leaves the VMs up and prints how to inspect them.
- On failure, save each node's console log and `journalctl -p warning`, and print the path.

Out of scope for now: running these inside `nix flake check`. The Nix build user would need vmnet and internet access, which is unproven.

## krunkit facts

Read from the source of krunkit 1.3.2, libkrun 1.19.4 and the docs of vmnet-helper 0.12.0. nixpkgs packages krunkit and vmnet-helper. Recheck these when versions change.

- **NAT:** krunkit has none built in. Run it under `vmnet-run -- krunkit ...`, which passes the network as file descriptor 4: `--device virtio-net,type=unixgram,fd=4,mac=...`.
- **Private network:** use `type=unixgram,path=<switch socket>,mac=...`. Don't use `unixSocketPath=`: it turns offloading on, which a simple frame switch can't handle.
- **cloud-init:** there is no `--cloud-init` flag. Attach a seed ISO with volume name `cidata`, made with nixpkgs `xorriso -as mkisofs -V cidata -J -r`. Don't use `hdiutil makehybrid`: on macOS 27.3 it failed with "Operation not permitted" and still left an empty or 2-byte file.
- **Disks:** there is no `deviceId`. Guest names follow command-line order, so always pass root (`/dev/vda`), then data (`/dev/vdb`), then the seed ISO last. Always give `format=raw`.
- **Stopping:** the REST API treats `Stop` and `HardStop` the same. Stop gracefully with `systemctl poweroff` over SSH.
- **EFI:** firmware is built in. `--bootloader` is accepted but its options are ignored.
- **Limits:** at most 61440 MiB of memory. `--nested` needs an M3 or newer.
- **GPU:** virtio-gpu with Venus is always on. The guest needs a DRM-enabled kernel and a Mesa with Venus. Ubuntu 26.04's stock kernel package includes `virtio-gpu` and its `mesa-vulkan-drivers` includes the Venus driver (`virtio_icd.json`). The GPU shows up as `/dev/dri/renderD128`, but Venus fails: the guest uses 4 KiB pages, macOS maps memory in 16 KiB units, and libkrun rejects the unaligned mapping (`vkCreateInstance` returns `ERROR_OUT_OF_HOST_MEMORY`).
- **Console:** Ubuntu's image doesn't log to krunkit's serial device. Add `console=hvc0` to the kernel command line through grub; it takes effect from the second boot, so the first one copies its journal to `/dev/hvc0`.
- **Discard:** when a guest discards the end of a disk, libkrun cuts the image file short. Restore the size before every boot.
- **Socket files:** each `path=` network leaves `$TMPDIR/krun-net-<pid>-<n>.sock` behind. Remove it when the VM stops.

## Design rules

- **Subnet:** give vmnet-helper an explicit subnet, `192.168.77.0/24` (vfkit uses `192.168.64.0/24`). DHCP is `.1`–`.99`, with `.1` the gateway; static IPs start at `.100`.
- **Isolation:** pass `--enable-isolation`. Nodes talk to each other only over the private switch.
- **MTU:** default 1280 on the NAT interface. Larger packets can be dropped silently by macOS NAT.
- **SSH:** always `/usr/bin/ssh`. macOS Local Network privacy can block Nix-built binaries from VM IPs.
- **Test traffic:** for the same reason, `forward()` and the test `kubeconfig()` tunnel through `ssh -L` to a free `127.0.0.1` port. The CLI's `roost <node> kubeconfig` uses the node's IP.
- **Kubeconfig TLS:** set `tls-server-name` to the node name, which the API server certificate covers. Never bake a NAT IP into a certificate: DHCP can change it.
- **Test isolation:** each run has its own state folder, `~/.local/share/roost/r/<id>/`, and its own private switch. It shares only base images and the SSH key. MACs come from a small pool that runs lock and reuse, so repeated runs don't use up the DHCP range (98 addresses, and leases last an hour).
- **DHCP identity:** guests must send their MAC as the DHCP client ID (netplan `dhcp-identifier: mac`). Never look a lease up by hostname: two runs of one test have the same hostnames.
- **MACs are placeholders** in the Nix output, filled in at runtime, so one build serves many runs.
- **Tests use DHCP only.** `mkTest` ignores static IPs, so blueprints must handle `ip == null`.
- **Cleanup** must happen on success, failure, Ctrl-C and SIGTERM, with no krunkit, vmnet-helper or switch process left behind. `vmnet-run` can't clean up if it is itself SIGKILLed, so a hard kill must signal its whole process group.
- **Socket paths** on macOS are limited to 104 bytes. Keep them short and fail with a clear message.
- **Base images** are converted to raw once, on the same APFS volume as the VM disks, then cloned with `cp -c`. `/nix` is a separate volume, so clones from it don't work.
- **VM names** are unique per Mac, not per project: each VM's folder records its project, and other projects refuse to touch it.
- **Data disk:** format only if blank. Never reformat a disk that has a filesystem.
- **Nothing user-specific in the Nix store.** Username and SSH key are placeholders filled in at runtime.
- **Pin every download by hash.** Use dated image URLs, not `latest` or `release`.
- **Fail before boot.** Typos and wrong types name the node and the option.

## Blueprints

A blueprint is one Nix file: `{ lib, pkgs }: { settings = { <name> = lib.mkOption { ... }; }; config = { node, fleet, settings }: { ... }; }`. See `examples/hello.nix`. `config` returns cloud-config, plus optional:

- `ready`: command(s) run as root in the guest until they succeed. Must pass for this node alone
- `fleetReady`: the same, but run only after every node of the fleet is up, for checks such as "all nodes joined"
- `artifacts`: directories shared read-only at `/opt/roost/<name>`
- `kubeconfig`: guest path of a kubeconfig; enables `kubeconfig` in the CLI and tests
- `notes`: text printed after `up`

Extending:

- A project adds its own with `blueprints.<name> = import ./x.nix`; the same name replaces a built-in.
- `blueprints` works on a fleet and on a role. A role's list is added to the fleet's.
- `settings` are Nix module options, so types, enums and null are checked before boot.
- `node.addr` is the address other nodes should use: the private IP, else the static IP. Blueprints don't work it out themselves.
- Two blueprints on one node that define the same artifact name are an error.

### kubeadm

A test cluster whose parts can be swapped. Settings can differ per role, so one cluster can mix runtimes and GPU nodes.

- `runtime`: `containerd` (default) or `crio`. CRI-O must match the Kubernetes minor version, so the default Kubernetes version is one that both support.
- `runtimeClasses`: extra OCI runtimes, each installed on the node and registered as a `RuntimeClass`. Start with `gvisor`; `crun` and `kata` can follow (Kata needs `--nested`).
- `cni`: `flannel` (default), `calico`, `cilium` or `none`.
- `certs`: certificate and CA lifetimes, key algorithm, and kubelet serving certificate rotation. Lifetimes can be short, so a test can watch expiry and renewal.
- `gpu`: `none` (default), `fake` (simulated devices, no compute) or `virtio` (the real virtio GPU, Vulkan only), with a device count.
- `clusterConfiguration`, `initConfiguration`, `joinConfiguration`, `kubeletConfiguration`, `kubeProxyConfiguration`: merged last into the generated kubeadm config, so every upstream option stays reachable.

Each runtime, runtime class and CNI is its own small file, and a project can add its own. Adding one must not require editing the core of the blueprint.

## Layout

```
flake.nix               roost package, lib.mkProject, lib.mkTest, templates
images.nix              pinned Ubuntu cloud image
lib/default.nix         mkProject
lib/test.nix            mkTest
lib/options.nix         schema
lib/topology.nix        vms/fleets -> nodes
lib/node.nix            node -> cloud-init files, bin/run, node.json
lib/util.nix            cloud-config merge, IP math, MACs
blueprints/             built-in blueprints
scripts/roost.py        CLI and VM lifecycle
scripts/roost_test.py   test driver; imports roost.py, never duplicates it
scripts/roost-switch.py user-mode Ethernet switch
examples/ templates/ docs/
```

`roost.py` keeps its state folder and project info in a context object, not module globals, so the test driver can use it.

## Build order

Finish and verify each phase before starting the next.

**0. Spike, before any project code. Done on 2026-12-24, macOS 27.3.1.** With hand-written commands, prove the items below. If Ubuntu doesn't boot or vmnet doesn't work, stop and report.
- [x] Ubuntu 26.04 server cloudimg boots (libkrun uses virtio-mmio)
- [x] cloud-init reads the seed ISO
- [x] Nix's `vmnet-run` works without root; the DHCP lease appears in `/var/db/dhcpd_leases`; SSH works
- [x] virtiofs works read-write, and read-only from `/nix/store`
- [x] two VMs share the NAT subnet from separate `vmnet-run` processes, and talk through the switch
- [x] with `dhcp-identifier: mac`, the lease is keyed by MAC
- [ ] Ubuntu loads `virtio-gpu` (it does) and `vulkaninfo --summary` shows Venus (it doesn't, see krunkit facts; this doesn't block phase 1)
- [x] SIGTERM to `vmnet-run` ends krunkit too, and guest poweroff ends the helper

**1. Single VMs. Done on 2026-12-24.** Schema, node rendering, blueprints on a VM (`settings`, `ready`, `artifacts`, `notes`), and the CLI lifecycle.

**2. Fleets.** Private network, then the k3s blueprint with `kubeconfig`, then etcd, Valkey, OpenSearch.

**3. `mkTest`.** Driver, run isolation, tunnels, cleanup.

**4. kubeadm.** containerd and flannel with one control plane first, then certificate rotation, gVisor, CRI-O and the other CNIs, then several control planes. Each option ships with an `mkTest` test.

**5. GPU.** Simulated GPUs in kubeadm first, then the virtio GPU: a VM is ready when `vulkaninfo --summary` shows Venus. Stock Ubuntu fails on page size, so this first needs a decision: a 16 KiB-page guest kernel or a patched Mesa. Don't add a third-party package repository without asking.

**6. Docs.** README, testing guide, blueprint guide, internals, and templates `vm`, `k3s` and `test`.

## Verifying work

- `nix flake check --no-build`. Nix can't read a git repository that uses the SHA-256 object format; there, use `path:$PWD`. New files must be `git add`ed first, or the flake can't see them.
- Lifecycle: `up`, `ssh`, `stop`, `up`, `rebuild` (a file in `/data` survives), `destroy --data`.
- `mkTest` from a *separate* flake: a pass exits 0; a failed assertion exits 1 and saves logs; Ctrl-C leaves nothing running; two runs at once both pass; `--keep` works.
- After each check, look for leftover processes: `pgrep -fl 'krunkit|vmnet-|roost-switch'`. Only kill ones you started.
- Run independent checks in parallel, but add up guest memory first.
- Report what you actually ran. If something was skipped or failed, say so.

## Working style

- Prefer the smallest thing that works. No options or abstractions without a current use.
- Comments explain why, not what.
- Update the docs in the same change as the behaviour.
- Ask before deleting VM state or data disks you didn't create.
- Commit or push only when asked.
