# Writing a blueprint

A blueprint is a reusable piece of setup for VMs: what to install, how to configure it, and how to tell that it works. `roost up` returns only once that check succeeds. If you need something in a single VM, `cloudInit` is simpler. Write a blueprint when you want to reuse the setup, give it settings, or connect several VMs.

## A small one

This blueprint runs a web server. Save it as `website.nix`:

```nix
{ lib, pkgs }:
{
  settings.greeting = lib.mkOption {
    type = lib.types.str;
    default = "hello";
    description = "Text of the page.";
  };

  config = { node, fleet, settings }: {
    packages = [ "nginx" ];
    write_files = [{
      path = "/var/www/html/index.html";
      content = "${settings.greeting} from ${node.name}\n";
    }];
    ready = "curl -sf http://127.0.0.1/";
    notes = "Website: http://$(roost ${node.name} ip)/";
  };
}
```

A project gives it a name and uses it:

```nix
{
  blueprints.website = import ./website.nix;
  vms.web = {
    blueprints = [ "website" ];
    website.greeting = "good morning";
  };
}
```

```sh
roost web up
curl "http://$(roost web ip)/"
```

If your project already has a blueprint with the name of a built-in one, yours is used.

## The parts

A blueprint is a function that gets `lib` and `pkgs` from nixpkgs. `pkgs` is for the Mac, not for the guest, so use it to download and prepare files, and not to get programs for the VM.

`settings` declares options in the same way as a NixOS module. A wrong name or type fails before anything boots, with the name of the VM and the option.

`config` is called once for each VM, and gets these arguments:

| Argument | Contents |
|---|---|
| `settings` | The values of the settings for this VM |
| `node` | This VM: `name`, `role`, `index`, `addr`, and its options, such as `memory` or `data.size` |
| `fleet` | `name`, and `nodes`, which lists all VMs of the fleet. A single VM is a fleet of one |

It returns [cloud-config](https://cloudinit.readthedocs.io/en/latest/reference/examples.html), such as `packages`, `write_files` and `runcmd`, and any of these keys:

| Key | Meaning |
|---|---|
| `ready` | Commands that must succeed as root before the VM counts as ready. They can't depend on other VMs |
| `fleetReady` | The same, but run once every VM of the fleet is ready, for example to check that all nodes joined |
| `artifacts` | Folders shared read-only at `/opt/roost/<name>` |
| `kubeconfig` | Path of a kubeconfig in the guest |
| `notes` | Text printed after `up` |

A VM can have several blueprints. roost appends their lists and merges their attribute sets, in the order of `blueprints`, and adds the VM's own `cloudInit` last.

```mermaid
flowchart LR
  boot[boot] --> cloud["cloud-init:<br/>packages, write_files, runcmd"]
  cloud --> ready["ready,<br/>on each VM"]
  ready --> all{"all VMs<br/>ready?"} --> fleet["fleetReady,<br/>on each VM"] --> notes[print notes]
```

roost runs each check again until it succeeds, for up to 10 minutes. Write checks that answer quickly, and test what users need: ask the service for something instead of checking that its process exists.

## Several VMs

In a fleet, a blueprint can give each role a different job. This one, `balancer.nix`, puts an HAProxy in front of web servers:

```nix
{ lib, pkgs }:
{
  config = { node, fleet, settings }:
    let
      servers = lib.filter (n: n.role == "web") fleet.nodes;
    in
    {
      packages = [ "haproxy" ];
      write_files = [{
        path = "/etc/haproxy/roost.cfg";
        content = ''
          defaults
            mode http
            timeout connect 2s
            timeout client 30s
            timeout server 30s
          listen web
            bind :80
        '' + lib.concatMapStrings (n: "  server ${n.name} ${n.addr}:80 check\n") servers;
      }];
      runcmd = [
        "echo 'CONFIG=/etc/haproxy/roost.cfg' > /etc/default/haproxy"
        "systemctl restart haproxy"
      ];
      ready = "systemctl is-active haproxy";
      fleetReady = map (n: "curl -sf http://127.0.0.1/ | grep -w ${n.name}") servers;
      notes = "Balancer: http://$(roost ${node.name} ip)/";
    };
}
```

```nix
{
  blueprints = {
    website = import ./website.nix;
    balancer = import ./balancer.nix;
  };
  fleets.site.roles = {
    proxy.blueprints = [ "balancer" ];
    web = { count = 2; blueprints = [ "website" ]; };
  };
}
```

`node.addr` is the address that other VMs of the fleet can reach. For a single VM it is the static address, or null.

Each check under `fleetReady` waits for an answer from one server, so `up` returns only when the balancer reaches both. It can't be in `ready`, because the web servers may still be booting then.

The VMs of a fleet boot at the same time. A service that needs another VM has to try again until that one is there. If starting it blocks until then, use `systemctl start --no-block` in `runcmd`, because cloud-init has to finish before other VMs count as ready.

## Files and programs

`packages` installs from Ubuntu's repositories, over the internet, on the first boot. The versions are those of the VM's [`snapshot` date](../README.md#package-versions). For another version, or a program that Ubuntu doesn't have, download it with Nix and share it as an artifact:

```nix
artifacts.valkey = pkgs.fetchzip {
  url = "https://download.valkey.io/releases/valkey-9.2.2-noble-arm64.tar.gz";
  hash = "sha256-6rVPOFm2Usfg2fwTQVpy14wNGtn3+1C8TU4DyfmV93U=";
};
```

The guest finds the files in `/opt/roost/valkey`. Nix downloads them once, and all VMs and test runs share that copy. If you don't know the hash, use `lib.fakeHash`, and Nix prints the right one.

The folder is mounted shortly after the boot. A service that uses it needs this line in the `[Unit]` section, or it may start too early:

```ini
RequiresMountsFor=/opt/roost/valkey
```

Don't put secrets in a blueprint. Everything in it ends up in the Nix store, where every user of the Mac can read it.

## Restarts and rebuilds

A VM lives through more than its first boot, so check these cases:

- After `stop` and `up`, cloud-init doesn't run `runcmd` again. Services have to be enabled to come back.
- When the configuration changes, the next `up` runs everything again on the same disk. Write commands so that a second run does no harm.
- `rebuild` replaces the OS disk but keeps the data disk. Store what should survive in `node.data.mount` if `node.data.size` is greater than 0.

If the setup needs a restart, for example for a new kernel, create the file `/run/roost-restart` in `runcmd`. `up` restarts the VM once and then goes on. Don't reboot from the inside: that only stops the VM.

## Testing it

`mkTest` runs a blueprint on VMs of its own. See the [testing guide](testing.md).

```nix
packages.aarch64-darwin.site = roost.lib.mkTest {
  name = "site";
  project = {
    blueprints = {
      website = import ./website.nix;
      balancer = import ./balancer.nix;
    };
    fleets.site.roles = {
      proxy.blueprints = [ "balancer" ];
      web = { count = 2; blueprints = [ "website" ]; };
    };
  };
  testScript = ''
    start_all()
    with subtest("the balancer skips a server that is down"):
        site_web_1.stop()
        site_proxy_1.wait_until_succeeds("for i in 1 2 3 4; do curl -sf http://127.0.0.1/ | grep site-web-2; done")
    with subtest("the server comes back"):
        site_web_1.start()
        site_proxy_1.wait_until_succeeds("curl -sf http://127.0.0.1/ | grep site-web-1")
  '';
};
```

While you write one, these commands help:

| Command | What it shows |
|---|---|
| `roost <vm> show` | The cloud-init files that your blueprint produces, without booting |
| `roost <vm> console` | The log of the running VM |
| `roost <vm> ssh -- sudo cat /var/log/cloud-init-output.log` | The output of `packages` and `runcmd` |

The [built-in blueprints](../blueprints) are examples too: [valkey.nix](../blueprints/valkey.nix) is a short one with a primary and replicas, and [k3s.nix](../blueprints/k3s.nix) has servers and agents.

`kubeadm` can be extended without a new blueprint. How to add a container runtime, runtime class, pod network or GPU type is described in [AGENTS.md](../AGENTS.md#kubeadm).
