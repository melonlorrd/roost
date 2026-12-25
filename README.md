# roost

roost runs Linux VMs and small clusters on Apple Silicon Macs. You describe them in Nix, and [krunkit](https://github.com/libkrun/krunkit) runs them as Ubuntu 26.04 guests. It needs macOS 26 or later and Nix, but no root and no daemon, and it installs nothing globally.

## Quick start

Start from a template:

```sh
nix flake init -t github:melonlorrd/roost
```

This is the template `vm`. For the others, add the name, as in `github:melonlorrd/roost#k3s`:

| Template | What you get |
|---|---|
| `vm` | A Linux VM for everyday use |
| `k3s` | A Kubernetes cluster with one server and two agents |
| `test` | An end-to-end test on a Kubernetes cluster |

The `flake.nix` of `vm` looks like this:

```nix
{
  inputs.roost.url = "github:melonlorrd/roost";

  outputs = { roost, ... }: roost.lib.mkProject {
    vms.dev = {
      cpus = 4;
      memory = 4096;
      data.size = 20;
      mounts = [{ tag = "project"; source = "."; target = "/mnt/project"; }];
      cloudInit.packages = [ "build-essential" ];
      snapshot = null; # always the newest Ubuntu packages
    };
  };
}
```

Then:

```sh
nix develop
roost dev up          # returns when the VM is ready
roost dev ssh
roost dev stop
roost dev rebuild     # fresh OS, same /data
roost dev destroy     # keeps the data disk; --data deletes it too
```

`roost help` lists every command, and `roost dev show` prints exactly what will run. After changing a VM's config, `stop` and `up` apply it, and `rebuild` gives a clean result.

Without a flake, put just the project (`{ vms.dev = { ... }; }`) in a file called `roost.nix`. If your flake already has outputs, merge the two with `nixpkgs.lib.recursiveUpdate (roost.lib.mkProject { ... }) { ... }`.

## Fleets

A fleet is a group of VMs with a private network between them. This one is a Kubernetes cluster:

```nix
fleets.k3s = {
  blueprints = [ "k3s" ];
  roles.server.count = 1;
  roles.agent = { count = 2; memory = 1024; };
};
```

```sh
roost @k3s up
roost k3s-server-1 kubeconfig > kubeconfig
KUBECONFIG=$PWD/kubeconfig kubectl get nodes
```

VMs are named after the fleet and role, such as `k3s-agent-2`, or `etcd-1` in a fleet that only sets `count`. Commands for the whole fleet start with `@`. A role can override any option of its fleet.

Each VM has two network interfaces. The first gives it internet access and lets the Mac reach it, but macOS keeps VMs apart there. The second connects the VMs of a fleet to each other, and they can use each other's names on it.

```mermaid
flowchart LR
  internet((Internet)) <--> mac[Mac]
  mac <-->|"NAT, 192.168.77.0/24"| server[k3s-server-1]
  mac <--> agent1[k3s-agent-1]
  mac <--> agent2[k3s-agent-2]
  server <-->|"private, 10.100.0.0/16"| switch{{switch}}
  agent1 <--> switch
  agent2 <--> switch
```

## Blueprints

A blueprint is a reusable piece of setup that `up` waits for. It works on a VM, a fleet or a single role.

| Blueprint | What you get | Main settings |
|---|---|---|
| `k3s` | Kubernetes. The role `agent` makes agents, any other role makes servers | `version`, `token`, `extraConfig` |
| `kubeadm` | Kubernetes with [parts you can swap](#kubeadm). The role `control` makes control planes, any other role makes workers | `version`, `runtime`, `runtimeClasses`, `cni`, `certs` |
| `etcd` | A cluster of all nodes | `version`, `extraConfig` |
| `valkey` | One primary, the rest replicas | `maxmemory`, `extraConfig` |
| `opensearch` | A cluster without the security plugin; give nodes 2 GB or more | `nodeRoles`, `heap`, `extraConfig` |
| `gpu` | [Vulkan on the Mac's GPU](#gpu) | |

Settings go next to the other options, as in `valkey.maxmemory = "256mb"`. If you set another `version`, set its `hash` too. These clusters are meant for development and tests: they have no passwords, or well-known ones.

You can write your own, as the [blueprint guide](docs/blueprints.md) explains. [examples/hello.nix](examples/hello.nix) is a complete one, and a project adds it like this:

```nix
{
  blueprints.hello = import ./hello.nix;
  vms.web = { blueprints = [ "hello" ]; hello.greeting = "hi"; };
}
```

## GPU

With `blueprints = [ "gpu" ]`, programs in the VM can use the Mac's GPU through Vulkan. There is no CUDA, OpenCL or Metal, and no display.

The blueprint installs a newer Ubuntu kernel, because the normal one can't do this yet. The first `up` therefore takes longer and boots the VM twice.

In a container, pass in the device `/dev/dri/renderD128`. The image needs its own Vulkan driver from Mesa. In an Ubuntu 26.04 image, that is `mesa-vulkan-drivers` from the normal package updates; the older 26.0.3 doesn't work.

## kubeadm

`k3s` is the quicker way to a cluster. `kubeadm` is for testing against a particular setup of Kubernetes, because you choose its parts. This cluster has three control planes, workers with two different runtimes, and certificates that expire after an hour:

```nix
fleets.k8s = {
  blueprints = [ "kubeadm" ];
  kubeadm = {
    cni = "cilium";
    certs = { validity = "1h"; kubeletServing = true; };
  };
  roles.control = { count = 3; data.size = 5; };
  roles.worker = { count = 2; kubeadm.runtimeClasses = [ "gvisor" ]; };
  roles.crio.kubeadm.runtime = "crio";
};
```

| Setting | Values |
|---|---|
| `runtime` | `containerd` (default) or `crio` |
| `runtimeClasses` | `gvisor`, `crun`. Each is registered as a `RuntimeClass`, and its pods go to the nodes that have it |
| `cni` | `flannel` (default), `calico`, `cilium`, or `none`, which leaves nodes `NotReady` until you install one |
| `gpu.type` | `none` (default), `fake` for [simulated GPUs](#simulated-gpus), or `virtio` for [the Mac's GPU](#the-macs-gpu) |
| `certs.validity`, `certs.caValidity` | Lifetimes, such as `"1h"` |
| `certs.algorithm` | Such as `"ECDSA-P256"` |
| `certs.kubeletServing` | `true` lets the cluster's CA sign the kubelets' serving certificates |
| `version`, `hash` | Kubernetes release |
| `componentArgs` | Versions and arguments of the parts, such as `containerd = { version = "..."; hash = "..."; }` or `cilium.values = { ... }` for Helm |
| `components` | Your own [runtimes, runtime classes, CNIs and GPU types](AGENTS.md#kubeadm) |

`runtime`, `runtimeClasses`, `gpu`, `version` and `kubeletConfiguration` can differ between roles. The other settings belong to the whole cluster, so set them on the fleet. For anything else, `clusterConfiguration`, `initConfiguration`, `joinConfiguration`, `kubeletConfiguration` and `kubeProxyConfiguration` are merged into [kubeadm's own configuration](https://kubernetes.io/docs/reference/config-api/kubeadm-config.v1beta4/). kubeadm reads all of this once, when it creates the cluster, so changes need a new cluster.

Kubelets renew their client certificates themselves, and their serving certificates too with `certs.kubeletServing`. For the control plane, run `sudo roost-renew-certs` on each control plane before its certificates expire, and then fetch a new kubeconfig.

A few things to know:

- Control planes need 2 CPUs and about 2 GB of memory. Give them a data disk if you want to `rebuild` them, because the cluster itself is on it.
- With several control planes the cluster survives the loss of one. A kubeconfig on the Mac points to a single control plane, so get one from another node if that one is down.
- A single node works as a fleet with `count = 1`. It then runs pods itself.

### Simulated GPUs

Nodes can offer GPUs that don't exist, to test how pods are scheduled on them:

```nix
roles.gpu = { count = 2; kubeadm.gpu = { type = "fake"; count = 4; resource = "nvidia.com/gpu"; }; };
```

Each of these nodes has four GPUs, and a pod asks for one with `resources.limits."nvidia.com/gpu" = 1`. The default name is `roost/gpu`. A pod that finds no free GPU waits, as it would on real hardware. In the pod, each GPU is a file such as `/dev/fake-gpu0` that behaves like `/dev/null`. Nothing can compute on it, and there are no drivers or tools such as `nvidia-smi`.

### The Mac's GPU

The GPU type `virtio` gives pods the same GPU as the [`gpu` blueprint](#gpu), which you don't need to add:

```nix
roles.gpu.kubeadm.gpu = { type = "virtio"; count = 4; };
```

A Mac has only one GPU, so `count` is the number of pods that can use it at once. Nothing divides its power or memory between them. The pod's image needs its own Vulkan driver, as described above.

## Tests

`mkTest` gives your own project an end-to-end test on real VMs. It boots them, runs a Python script against them and deletes them again, also when the test fails or you press Ctrl-C.

```nix
packages.aarch64-darwin.e2e = roost.lib.mkTest {
  name = "myapp-e2e";
  project.fleets.k3s = {
    blueprints = [ "k3s" ];
    roles.server.count = 1;
    roles.agent.count = 1;
  };
  hostPackages = [ pkgs.kubectl ];
  testScript = ''
    start_all()
    env = {"KUBECONFIG": k3s_server_1.kubeconfig()}
    host.succeed("kubectl apply -f deploy/", env=env)
    host.wait_until_succeeds("kubectl rollout status deploy/myapp --timeout=5s", env=env)
    k3s_agent_1.succeed("systemctl is-active k3s-agent")
  '';
};
```

`nix run .#e2e` exits with 0 or 1. An existing test suite plugs in with `host.succeed("go test ./e2e/...", env=env)`. `project` takes the same options as `mkProject`, but static addresses are ignored, and relative mounts start in the folder where you run the test. Several tests can run at the same time, as long as the Mac has enough memory.

The script can use `host`, which is the Mac, and one object per VM, such as `k3s_server_1` for `k3s-server-1`. If a test fails, roost keeps the logs of its VMs and prints where they are. `nix run .#e2e -- --keep` leaves the VMs running and prints how to reach them.

The [testing guide](docs/testing.md) describes everything that a script can do, with recipes for your own programs, container images and failures.

## Options

| Option | Default | Notes |
|---|---|---|
| `cpus` | `2` | |
| `memory` | `2048` | MiB, from 768 to 61440 |
| `disk` | `20` | OS disk in GiB. It can grow but not shrink |
| `data.size`, `data.mount` | `0`, `"/data"` | A data disk in GiB, kept by `rebuild` |
| `mounts` | `[ ]` | Mac folders to share, each with a `tag`, `source` and `target` |
| `cloudInit` | `{ }` | Extra [cloud-config](https://cloudinit.readthedocs.io/en/latest/reference/examples.html), merged last |
| `blueprints` | `[ ]` | |
| `snapshot` | a tested date | Date of the [Ubuntu packages](#package-versions) to install, or `null` for the newest |
| `mtu` | `1280` | For the NAT interface |
| `ip` | `null` | VMs only. DHCP, or a static address from 192.168.77.100 to .254 |
| `count`, `roles` | | Fleets only |

## Package versions

roost pins everything it downloads itself. Packages from Ubuntu come from a [snapshot](https://snapshot.ubuntu.com) of its repositories on a fixed date, so that a new VM gets the same versions every time. The date moves only when you update roost or set your own:

```nix
vms.ci.snapshot = "20261214T000000Z";
```

The snapshot server can be slower than Ubuntu's normal one, which you notice with large packages. Security updates wait for the date as well. An everyday VM should therefore set `snapshot = null`, as the template does, and then gets the newest packages and Ubuntu's automatic updates. In a fleet, only the whole fleet can turn it off, not a single role.

The date doesn't cover other package repositories you add, or container images. An earlier date doesn't downgrade an existing VM; `rebuild` does.

## Files

Disks, logs and the SSH key are in `~/.local/share/roost`, or in `$ROOST_HOME` if you set it. Your Mac user name is also the user in the guest. All projects on a Mac share one set of VM names, and roost refuses to touch a VM that belongs to another project.
