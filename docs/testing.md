# Testing with roost

This guide shows how to test your project on real Linux VMs. A test boots its own VMs, runs a Python script against them, and deletes them again. For the options of VMs and fleets, see the [README](../README.md).

## A first test

The template is a complete test: it deploys a small web app to a Kubernetes cluster and restarts a node under it.

```sh
nix flake init -t github:melonlorrd/roost#test
nix run .#e2e
```

| File | Contents |
|---|---|
| `flake.nix` | The VMs, and the command `e2e` |
| `test.py` | What to check |
| `deploy/` | The app that gets deployed |

If your project has a flake already, add the `roost` input and the package `e2e` to it instead:

```nix
packages.aarch64-darwin.e2e = roost.lib.mkTest {
  name = "myapp-e2e";
  project.fleets.k3s = {
    blueprints = [ "k3s" ];
    roles.server = { };
    roles.agent.memory = 1024;
  };
  hostPackages = [ pkgs.kubectl ];
  testScript = builtins.readFile ./test.py;
};
```

`project` takes the same options as `mkProject`, but static addresses are ignored, because two tests at once can't share one. Relative `mounts` start in the folder where you run the test. `hostPackages` are programs that the script can use on the Mac.

A new file has to be known to git before a flake can see it, so run `git add` first.

## What happens in a run

```mermaid
flowchart LR
  boot["start_all()<br/>boot, wait until ready"] --> script[rest of the script]
  script -->|passed| clean[delete the VMs] --> zero[exit 0]
  script -->|failed| logs[save logs,<br/>delete the VMs] --> one[exit 1]
```

Every run has its own VMs, disks and private networks. It doesn't touch the VMs you use every day, and several tests can run at once if the Mac has enough memory. Ctrl-C also deletes everything.

`start_all()` returns when SSH, cloud-init and the checks of every blueprint have succeeded. With the `k3s` blueprint, for example, all nodes are `Ready` by then, so you don't have to wait for the cluster yourself.

## The script

The script is ordinary Python, and can import anything from the standard library. It gets these names:

| Name | What it is |
|---|---|
| `host` | The Mac. Commands run in the folder where you started the test |
| `k3s_server_1` | The VM `k3s-server-1`. Each VM has a variable like this |
| `nodes` | All VMs by name, as in `nodes["k3s-server-1"]` |
| `start_all()` | Boots all VMs at once and waits until fleets are complete |
| `with subtest(name):` | Names a part of the test in the output |

These are the methods of `host` and of VMs:

| Call | On | What it does |
|---|---|---|
| `succeed(cmd)` | both | Runs a command that must succeed, and returns its output |
| `fail(cmd)` | both | Runs a command that must fail, and returns its output |
| `execute(cmd)` | both | Returns the exit code and output |
| `wait_until_succeeds(cmd)` | both | Tries again every second, and returns the output |
| `start()`, `stop()` | VM | Boots until ready, or shuts down |
| `wait_for_unit(unit)` | VM | Waits for a systemd unit, and fails at once if the unit has failed |
| `wait_for_open_port(port)` | VM | Waits until something listens on the port |
| `copy_to(source, target)`, `copy_from(source, target)` | VM | Copies a file or folder; `target` is the path of the copy itself |
| `forward(port)` | VM | Returns a port on `127.0.0.1` that leads to the VM's port |
| `kubeconfig()` | VM | Returns the path of a kubeconfig for the Mac |

Commands run in bash with `set -euo pipefail`, and as root in a VM. Everything that runs a command or waits takes a `timeout` in seconds, 900 by default. The first four calls also take `env`, a dictionary of environment variables.

A failed command or `assert` ends the test. The output then shows the line of the script.

## Recipes

### Run an existing test suite

Boot the VMs with roost and leave the checking to your own tests:

```python
start_all()
env = {"KUBECONFIG": k3s_server_1.kubeconfig()}
host.succeed("go test ./e2e/...", env=env)
```

### Test a program you have just built

The guests are arm64 Linux, so build for that and copy the result:

```python
host.succeed("GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o build/app .")
box.copy_to("build/app", "/usr/local/bin/app")
box.succeed("app --version")
```

### Test a container image you have just built

Import the image, so that the cluster doesn't need a registry:

```python
host.succeed("docker build --platform linux/arm64 -t myapp:test . && docker save myapp:test -o build/myapp.tar")
for node in nodes.values():
    node.copy_to("build/myapp.tar", "/tmp/myapp.tar")
    node.succeed("k3s ctr images import /tmp/myapp.tar")
```

Use a tag other than `latest`, or set `imagePullPolicy: Never`, or Kubernetes tries to pull the image anyway. With `kubeadm` and containerd, the command is `ctr -n k8s.io images import`.

### Reach a service from the Mac

```python
port = box.forward(8080)
host.succeed(f"curl -sf http://127.0.0.1:{port}/health")
```

Tunnels close when a VM stops. Call `forward` or `kubeconfig` again after a restart.

### Test failures

Restart a node, or cut it off from the rest of its fleet:

```python
k3s_agent_1.stop()
k3s_agent_1.start()

k3s_agent_1.succeed("ip link set private down")
k3s_agent_1.succeed("ip link set private up")
```

The Mac still reaches a VM that is cut off, because it uses the other network interface.

### Test several versions

A test is a normal Nix value, so a function can make one per version:

```nix
packages.aarch64-darwin = lib.mapAttrs'
  (name: kubernetes: lib.nameValuePair "e2e-${name}" (roost.lib.mkTest {
    name = "e2e-${name}";
    project.fleets.k8s = { blueprints = [ "kubeadm" ]; kubeadm = kubernetes; };
    testScript = builtins.readFile ./test.py;
  }))
  {
    containerd = { runtime = "containerd"; };
    crio = { runtime = "crio"; };
  };
```

## When a test fails

roost keeps the logs of the VMs and prints the folder they are in. Each VM has these:

| File | Contents |
|---|---|
| `console.log` | The boot, as seen on the VM's console |
| `journal.log` | Warnings and errors since the last boot |
| `cloud-init-output.log` | The output of the setup |
| `run.log` | Messages of krunkit |

To look around in the VMs yourself, keep them:

```sh
nix run .#e2e -- --keep
```

At the end, this prints an SSH command for every VM, the kubeconfig if there is one, and the command that deletes the VMs. `roost runs` lists what earlier runs left behind, and `roost runs clean` deletes it. `nix run github:melonlorrd/roost -- runs` does the same without a project.

## The same result next month

A test should fail because of your change, not because something else was updated. roost pins the Ubuntu image, the blueprints' software and Ubuntu's packages, and your `flake.lock` pins roost. Container images are up to you: refer to them by digest, as in `nginx@sha256:...`, if a tag can move.

## In CI

A test needs an Apple Silicon Mac with macOS 26 or later, Nix, and internet access. It exits with 0 or 1, and cleans up when it gets SIGTERM, so it needs nothing special from the CI system. Hosted macOS runners are usually VMs themselves and can't run other VMs, so plan for a Mac of your own.

The first run downloads the Ubuntu image and what the blueprints need. Later runs reuse both, from `~/.local/share/roost` and the Nix store.
