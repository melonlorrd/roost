"""roost: VM lifecycle. Nix renders each node; this prepares its disks, runs bin/run and waits.

Started by the `roost` wrapper in flake.nix, which sets ROOST_SELF and puts qemu-img and xorriso on PATH.
"""
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path
from subprocess import DEVNULL, PIPE, STDOUT

LEASES = Path("/var/db/dhcpd_leases")
# Apple's own ssh: macOS Local Network privacy can block other binaries from reaching VM IPs.
SSH = "/usr/bin/ssh"
NIX = ["nix", "--extra-experimental-features", "nix-command flakes", "--option", "warn-dirty", "false"]
GiB = 1 << 30
BOOT_TIMEOUT = 180
ROW = "{:<20} {:<8} {:>4} {:>6}  {:<15} {}"

USAGE = """\
usage: roost list                       every VM in the project and its state
       roost <vm> up                    create on first use, boot, wait until ready
       roost <vm> ssh [-- cmd]          log in, or run a command
       roost <vm> stop | kill           shut down cleanly | power off
       roost <vm> status | ip           state | address, reachable from the Mac
       roost <vm> console               follow the console log
       roost <vm> show                  print the generated cloud-init files and krunkit command
       roost <vm> destroy [--data]      delete the VM; keeps the data disk unless --data
       roost <vm> rebuild [--data]      destroy + up: a fresh OS with the same data disk

roost looks for roost.nix or flake.nix in this folder and its parents.
Override with ROOST_FILE=<file.nix> or ROOST_FLAKE=<flake ref>.
ROOST_READY_TIMEOUT sets how many seconds cloud-init and each ready check may take (default 600)."""


class Fail(Exception):
    pass


def say(msg):
    print(f"roost: {msg}", flush=True)


def run(cmd, what):
    """Run a tool that should be silent; show its output only if it fails."""
    r = subprocess.run(cmd, stdin=DEVNULL, stdout=PIPE, stderr=STDOUT, text=True)
    if r.returncode:
        raise Fail(f"{what} failed:\n{r.stdout.strip()}")


def nix(*args):
    r = subprocess.run([*NIX, *args], stdin=DEVNULL, stdout=PIPE, text=True)
    if r.returncode:
        raise Fail(f"nix {args[0]} failed (see the error above)")
    return r.stdout.strip()


def grow(path, gib):
    path.touch()
    if path.stat().st_size < gib * GiB:
        os.truncate(path, gib * GiB)


def human(n):
    for unit in "BKMG":
        if n < 1024:
            break
        n /= 1024
    else:
        unit = "T"
    return f"{n:.0f}{unit}" if unit == "B" or n >= 10 else f"{n:.1f}{unit}"


def lease_ip(mac):
    """The address macOS gave this MAC. Its lease file drops leading zeros."""
    try:
        text = LEASES.read_text()
    except OSError:
        return None
    hw = "1," + ":".join(f"{int(x, 16):x}" for x in mac.split(":"))
    for block in re.findall(r"\{(.*?)\}", text, re.S):
        fields = dict(line.strip().split("=", 1) for line in block.splitlines() if "=" in line)
        if fields.get("hw_address") == hw:
            return fields.get("ip_address")
    return None


class Project:
    """Where the VMs are defined: a roost.nix file or a flake."""

    def __init__(self):
        file, flake = os.environ.get("ROOST_FILE"), os.environ.get("ROOST_FLAKE")
        self.file = self.flake = None
        if file:
            self.file = Path(file).resolve()
        elif flake:
            self.flake = flake
        else:
            for d in [Path.cwd(), *Path.cwd().parents]:
                if (d / "roost.nix").is_file():
                    self.file = d / "roost.nix"
                    break
                if (d / "flake.nix").is_file():
                    self.flake = str(d)
                    break
            else:
                raise Fail("no roost.nix or flake.nix here or in a parent folder (or set ROOST_FILE / ROOST_FLAKE)")
        if self.file and not self.file.is_file():
            raise Fail(f"{self.file} does not exist")

        if self.file:
            self.folder = self.file.parent
        else:
            path = Path(self.flake.removeprefix("path:")).expanduser()
            self.folder = path.resolve() if path.is_dir() else None
        self.id = str(self.folder or self.flake)

    def attr(self, name):
        """nix arguments that select an output of the project."""
        if self.flake:
            return [f"{self.flake}#{name}"]
        project = f"(/. + {json.dumps(str(self.file))})"
        lib = f"(builtins.getFlake {json.dumps('path:' + os.environ['ROOST_SELF'])}).lib"
        return ["--impure", "--expr", f"({lib}.mkProject {project}).legacyPackages.aarch64-darwin.{name}"]


class Roost:
    def __init__(self, home, project, info):
        self.home = home
        self.project = project
        self.nodes = info["nodes"]
        self.key = home / "id_ed25519"
        self.user = os.environ.get("USER") or os.getlogin()
        self.timeout = int(os.environ.get("ROOST_READY_TIMEOUT", 600))
        if "," in str(home):
            raise Fail(f"krunkit can't handle a comma in the path {home}")

    def dir(self, name):
        return self.home / name

    def mac(self, name):
        h = hashlib.sha256(name.encode()).hexdigest()
        return ":".join(["02", *(h[i:i + 2] for i in range(0, 10, 2))])

    @contextmanager
    def lock(self, name):
        """One roost at a time may boot, stop or delete a VM: two krunkits on one disk corrupt it."""
        path = self.home / "locks" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "w") as f:
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                say(f"waiting for another roost command on {name}...")
                fcntl.flock(f, fcntl.LOCK_EX)
            yield

    # Two projects may both call a VM "dev". Without this, one could boot or delete the other's disks.
    def owner(self, name):
        try:
            return (self.dir(name) / "project").read_text().strip()
        except FileNotFoundError:
            return None

    def check_owner(self, name):
        owner = self.owner(name)
        if owner not in (None, self.project.id):
            raise Fail(f"a VM named '{name}' already belongs to {owner}. Use another name here, or if that project "
                       f"moved to this folder, put {self.project.id} in {self.dir(name)}/project")

    # Processes. The VM runs in its own process group, led by vmnet-run.

    def group(self, name):
        """(pgid, command lines) of the VM's live processes, or (None, [])."""
        try:
            pgid = int((self.dir(name) / "pid").read_text())
        except (OSError, ValueError):
            return None, []
        out = subprocess.run(["/bin/ps", "-axww", "-o", "pgid=,stat=,command="], stdout=PIPE, text=True).stdout
        rows = [line.split(None, 2) for line in out.splitlines()]
        cmds = [r[2] for r in rows if len(r) == 3 and r[0] == str(pgid) and not r[1].startswith("Z")]
        # The id may have been reused since a reboot, so make sure it really is this VM. bin/run gets the folder as
        # an argument, vmnet-run and krunkit get the disk's path.
        d = str(self.dir(name))
        return (pgid, cmds) if any(f"{d}/disk.raw" in c or f" {d} " in c for c in cmds) else (None, [])

    def running(self, name):
        return self.group(name)[0] is not None

    def wait_exit(self, name, secs):
        deadline = time.monotonic() + secs
        while self.running(name):
            if time.monotonic() > deadline:
                return False
            time.sleep(0.3)
        return True

    def power_off(self, name):
        # Signal the whole group: if vmnet-run is gone, krunkit and vmnet-helper are orphans.
        pgid, _ = self.group(name)
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if pgid is None:
                break
            try:
                os.killpg(pgid, sig)
            except ProcessLookupError:
                break
            if self.wait_exit(name, 5):
                break
        (self.dir(name) / "pid").unlink(missing_ok=True)

    # SSH

    def ip(self, name):
        return self.nodes[name]["ip"] or lease_ip(self.mac(name))

    def ssh_cmd(self, name, *cmd, batch=True):
        opts = ["IdentitiesOnly=yes", "StrictHostKeyChecking=no", "UserKnownHostsFile=/dev/null", "LogLevel=ERROR",
                "ConnectTimeout=3", "ServerAliveInterval=5"] + (["BatchMode=yes"] if batch else [])
        return [SSH, "-F", "/dev/null", "-i", str(self.key), *(a for o in opts for a in ("-o", o)),
                "-l", self.user, self.ip(name), *cmd]

    def ssh_run(self, name, cmd, timeout=30):
        """(exit code, output). 255 means that SSH itself failed."""
        if not self.ip(name):
            return 255, "no address yet"
        try:
            r = subprocess.run(self.ssh_cmd(name, cmd), stdin=DEVNULL, stdout=PIPE, stderr=STDOUT, text=True,
                               errors="replace", timeout=max(timeout, 1))
            return r.returncode, r.stdout.strip()
        except subprocess.TimeoutExpired:
            return 255, "timed out"

    # Creating and booting

    def build(self, name, *args):
        return Path(nix("build", *args, "--print-out-paths", *self.project.attr(f'nodes."{name}"')))

    def ensure_key(self):
        with self.lock(".key"):
            if not self.key.exists():
                run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "roost", "-f", self.key], "ssh-keygen")

    def base_image(self, image):
        """krunkit needs raw disks, and APFS clones only work within a volume, so /nix can't hold the base."""
        base = self.home / "images" / f"{Path(image).stem}.raw"  # the name includes the store hash
        base.parent.mkdir(parents=True, exist_ok=True)
        with self.lock(".image"):
            if not base.exists():
                say("converting the Ubuntu image (once)...")
                tmp = base.with_suffix(".tmp")
                run(["qemu-img", "convert", "-O", "raw", image, tmp], "converting the image")
                tmp.chmod(0o444)
                tmp.rename(base)
        return base

    def mount_sources(self, name, sources):
        for source in sources:
            path = Path(source).expanduser()
            if not path.is_absolute():
                if not self.project.folder:
                    raise Fail(f"{name}: mount source '{source}' is relative, but the project is not a local folder")
                path = self.project.folder / path
            path = path.resolve()
            if not path.is_dir():
                raise Fail(f"{name}: mount source {path} is not a folder on this Mac")
            if "," in str(path):
                raise Fail(f"{name}: krunkit can't share {path}: the path contains a comma")
            yield path

    def boot(self, name):
        d = self.dir(name)
        d.mkdir(parents=True, exist_ok=True)
        (d / "project").write_text(self.project.id + "\n")
        # The link keeps the garbage collector away from what the running VM uses.
        out = self.build(name, "--out-link", str(d / "result"))
        node = json.loads((out / "node.json").read_text())
        mounts = list(self.mount_sources(name, node["mounts"]))
        self.ensure_key()

        disk = d / "disk.raw"
        if not disk.exists():
            tmp = d / "disk.tmp"
            tmp.unlink(missing_ok=True)
            run(["/bin/cp", "-c", self.base_image(node["image"]), tmp], "cloning the base image")
            tmp.chmod(0o644)
            tmp.rename(disk)
        grow(disk, node["diskGiB"])
        if node["dataGiB"]:
            grow(d / "data.raw", node["dataGiB"])

        seed = d / "cloud-init"
        seed.mkdir(exist_ok=True)
        values = {"@ROOST_USER@": self.user, "@ROOST_MAC@": self.mac(name),
                  "@ROOST_SSH_KEY@": Path(f"{self.key}.pub").read_text().strip()}
        for src in (out / "cloud-init").iterdir():
            text = src.read_text()
            for placeholder, value in values.items():
                text = text.replace(placeholder, value)
            (seed / src.name).write_text(text)
        (d / "seed.iso").unlink(missing_ok=True)
        run(["xorriso", "-as", "mkisofs", "-V", "cidata", "-J", "-r", "-o", d / "seed.iso", seed], "making the seed ISO")

        (d / "console.log").unlink(missing_ok=True)
        with open(d / "run.log", "w") as log:
            vm = subprocess.Popen([out / "bin/run", d, self.mac(name), *mounts],
                                  stdin=DEVNULL, stdout=log, stderr=STDOUT, start_new_session=True)
        (d / "pid").write_text(str(vm.pid))

    def check_alive(self, name):
        if not self.running(name):
            log = self.dir(name) / "run.log"
            tail = "\n".join(log.read_text(errors="replace").splitlines()[-15:]) if log.exists() else ""
            raise Fail(f"{name} stopped while starting; the end of {log}:\n{tail}")

    def wait_ready(self, name):
        node = json.loads((self.dir(name) / "result/node.json").read_text())

        # Compare the MAC too: an old lease may point at an address that another VM has now.
        probe = f"grep -qx {self.mac(name)} /sys/class/net/*/address"
        deadline = time.monotonic() + BOOT_TIMEOUT
        while self.ssh_run(name, probe)[0] != 0:
            self.check_alive(name)
            if time.monotonic() > deadline:
                raise Fail(f"{name}: no SSH after {BOOT_TIMEOUT}s (see: roost {name} console)")
            time.sleep(0.5)

        say(f"{name}: SSH is up at {self.ip(name)}, waiting for cloud-init...")
        deadline = time.monotonic() + self.timeout
        while True:
            code, out = self.ssh_run(name, "sudo cloud-init status --wait --long", deadline - time.monotonic())
            if code != 255:
                break
            self.check_alive(name)
            if time.monotonic() > deadline:
                raise Fail(f"{name}: cloud-init did not finish in {self.timeout}s (see: roost {name} console)")
            time.sleep(1)
        out = out.lstrip(".")  # --wait prints a dot per second
        if code == 2:
            say(f"{name}: warning, cloud-init finished with recoverable errors:\n{out}")
        elif code:
            raise Fail(f"{name}: cloud-init failed (see: roost {name} ssh -- sudo cat /var/log/cloud-init-output.log)\n{out}")

        for check in node["ready"]:
            say(f"{name}: waiting for: {check}")
            deadline = time.monotonic() + self.timeout
            while True:
                code, out = self.ssh_run(name, f"sudo sh -c {shlex.quote(check)}")
                if code == 0:
                    break
                self.check_alive(name)
                if time.monotonic() > deadline:
                    raise Fail(f"{name}: not ready after {self.timeout}s: {check}\n{out}")
                time.sleep(1)

        say(f"{name} is ready ({self.ip(name)})")
        if node["notes"]:
            print(node["notes"])

    # Commands

    def up(self, name):
        with self.lock(name):
            if not self.running(name):
                say(f"booting {name}...")
                self.boot(name)
        self.wait_ready(name)

    def ssh(self, name, *cmd):
        self.need_running(name)
        os.execv(SSH, self.ssh_cmd(name, *(cmd[1:] if cmd[:1] == ("--",) else cmd), batch=False))

    def need_running(self, name):
        if not self.running(name):
            raise Fail(f"{name} is not running (roost {name} up)")
        if not self.ip(name):
            raise Fail(f"{name} has no address yet")

    def _stop(self, name):
        if self.running(name):
            say(f"stopping {name}...")
            # The exit code says nothing: the connection may drop first.
            self.ssh_run(name, "sudo systemctl poweroff")
            if not self.wait_exit(name, 60):
                say(f"{name} did not shut down in 60s, powering it off")
        self.power_off(name)

    def stop(self, name):
        with self.lock(name):
            self._stop(name)
        say(f"{name} is stopped")

    def kill(self, name):
        with self.lock(name):
            self.power_off(name)
        say(f"{name} is powered off")

    def destroy(self, name, *args):
        d = self.dir(name)
        with self.lock(name):
            keep = (d / "data.raw").exists() and "--data" not in args
            # A clean shutdown lets the guest flush the data disk.
            self._stop(name) if keep else self.power_off(name)
            if keep:
                for f in d.iterdir():
                    if f.name not in ("data.raw", "project"):
                        shutil.rmtree(f) if f.is_dir() and not f.is_symlink() else f.unlink()
            elif d.exists():
                shutil.rmtree(d)
        say(f"destroyed {name}" + (", kept its data disk (--data deletes it too)" if keep else ""))

    def rebuild(self, name, *args):
        # Build first, so a broken config doesn't cost you the VM.
        self.build(name, "--no-link")
        self.destroy(name, *args)
        self.up(name)

    def show_ip(self, name):
        self.need_running(name)
        print(self.ip(name))

    def console(self, name):
        log = self.dir(name) / "console.log"
        if not log.exists():
            raise Fail(f"{name} has no console log yet (roost {name} up)")
        os.execv("/usr/bin/tail", ["tail", "-n", "100", "-F", str(log)])

    def show(self, name):
        out = self.build(name, "--no-link")
        print(out)
        for f in ("cloud-init/user-data", "cloud-init/meta-data", "cloud-init/network-config", "bin/run", "node.json"):
            print(f"\n==> {f}\n{(out / f).read_text().rstrip()}")

    def status(self, *names):
        print(ROW.format("VM", "STATE", "CPUS", "MEMORY", "IP", "DATA DISK"))
        for name in names:
            node, d = self.nodes[name], self.dir(name)
            state, ip, data = "absent", None, ""
            if self.owner(name) not in (None, self.project.id):
                state, data = "conflict", f"the name is used by {self.owner(name)}"
            else:
                if self.running(name):
                    state, ip = "running", self.ip(name)
                elif (d / "disk.raw").exists():
                    state = "stopped"
                if (d / "data.raw").exists():
                    st = (d / "data.raw").stat()
                    data = f"{st.st_size // GiB}G ({human(st.st_blocks * 512)} used)"
            print(ROW.format(name, state, node["cpus"], f"{node['memory'] / 1024:g}G", ip or "-", data))

    def list(self):
        self.status(*sorted(self.nodes))
        for d in sorted(p.parent for p in self.home.glob("*/project")):
            if d.name not in self.nodes and self.owner(d.name) == self.project.id:
                state = "running" if self.running(d.name) else "orphan"
                print(ROW.format(d.name, state, "-", "-", "-", f"no longer in the project; its files are in {d}"))


COMMANDS = {
    "up": Roost.up, "ssh": Roost.ssh, "stop": Roost.stop, "kill": Roost.kill, "status": Roost.status,
    "ip": Roost.show_ip, "console": Roost.console, "show": Roost.show,
    "destroy": Roost.destroy, "rebuild": Roost.rebuild,
}


def main(argv):
    if not argv or argv[0] in ("-h", "--help", "help"):
        print(USAGE)
        return
    name, cmd, args = argv[0], argv[1] if len(argv) > 1 else "status", argv[2:]
    if name == "list":
        if len(argv) > 1:
            raise Fail("usage: roost list")
    elif cmd not in COMMANDS:
        raise Fail(f"unknown command '{cmd}' (commands: {' '.join(COMMANDS)})")
    elif cmd in ("destroy", "rebuild") and args not in ([], ["--data"]):
        raise Fail(f"usage: roost {name} {cmd} [--data]")
    elif cmd not in ("ssh", "destroy", "rebuild") and args:
        raise Fail(f"roost {name} {cmd} takes no arguments")

    home = Path(os.environ.get("ROOST_HOME") or Path.home() / ".local/share/roost")
    project = Project()
    roost = Roost(home, project, json.loads(nix("eval", "--json", *project.attr("roostInfo"))))
    if name == "list":
        roost.list()
        return
    if name not in roost.nodes:
        raise Fail(f"no VM '{name}' in {project.id} (VMs: {', '.join(sorted(roost.nodes)) or 'none'})")
    if cmd not in ("status", "show"):
        roost.check_owner(name)
    COMMANDS[cmd](roost, name, *args)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Fail as e:
        sys.exit(f"roost: {e}")
    except KeyboardInterrupt:
        sys.exit(130)
