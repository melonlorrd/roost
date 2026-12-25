"""roost: VM lifecycle. Nix renders each VM; this prepares its disks, starts it and waits until it is ready.

Run it through the `roost` wrapper in flake.nix, which sets ROOST_SELF and PATH.
"""
import fcntl
import hashlib
import itertools
import json
import os
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from subprocess import DEVNULL, PIPE, STDOUT
from types import SimpleNamespace

LEASES = Path("/var/db/dhcpd_leases")
# Apple's ssh, because macOS Local Network privacy can block other binaries from reaching VMs.
SSH = "/usr/bin/ssh"
SWITCH = Path(__file__).with_name("roost-switch.py")
NIX = ["nix", "--extra-experimental-features", "nix-command flakes", "--option", "warn-dirty", "false"]
GiB = 1 << 30
BOOT_TIMEOUT = 180
# cloud-init may download a lot, and ends by itself if something fails.
SETUP_TIMEOUT = 1800
READY_TIMEOUT = int(os.environ.get("ROOST_READY_TIMEOUT", 600))
MAX_SOCKET_PATH = 103
STATUS_ROW = "{:<20} {:<8} {:>4} {:>6}  {:<15} {:<12} {}"

USAGE = """\
usage: roost list                       every VM in the project and its state
       roost <vm> up                    create on first use, boot, wait until ready
       roost <vm> ssh [-- cmd]          log in, or run a command
       roost <vm> stop | kill           shut down cleanly | power off
       roost <vm> status | ip           state | address, reachable from the Mac
       roost <vm> console               follow the console log
       roost <vm> show                  print the generated cloud-init files and krunkit command
       roost <vm> kubeconfig            print a kubeconfig that works on the Mac
       roost <vm> destroy [--data]      delete the VM; keeps the data disk unless --data
       roost <vm> rebuild [--data]      destroy + up: a fresh OS with the same data disk
       roost @<fleet> up | stop | kill | destroy | rebuild | status
                                        the same, for every VM of a fleet at once
       roost @<fleet> ssh -- <cmd>      run a command on every VM, one after another
       roost net [list | stop <fleet>]  private networks; they start and stop with their VMs
       roost runs [list | clean [<id>]] what test runs left behind: kept VMs and logs of failures

roost looks for roost.nix or flake.nix in this folder and its parents.
Override with ROOST_FILE=<file.nix> or ROOST_FLAKE=<flake ref>.
ROOST_READY_TIMEOUT sets how many seconds each ready check may take (default 600)."""


class Fail(Exception):
    """An error to show the user without a traceback."""


def say(msg):
    print(f"roost: {msg}", flush=True)


def run(cmd, what):
    r = subprocess.run(cmd, stdin=DEVNULL, stdout=PIPE, stderr=STDOUT, text=True)
    if r.returncode:
        raise Fail(f"{what} failed:\n{r.stdout.strip()}")


def read(path):
    try:
        return path.read_text().strip()
    except FileNotFoundError:
        return None


def delete_files(folder, keep):
    for f in folder.iterdir():
        if keep(f):
            continue
        if f.is_dir() and not f.is_symlink():
            shutil.rmtree(f)
        else:
            f.unlink()


def parallel(names, fn):
    """Run fn(name) for all names at once, and report failures after all have finished."""
    errors = []

    def call(name):
        try:
            fn(name)
        except Exception as e:
            errors.append(str(e) if isinstance(e, Fail) else repr(e))

    # Daemon threads, so that Ctrl-C ends roost immediately.
    threads = [threading.Thread(target=call, args=(name,), daemon=True) for name in names]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if errors:
        raise Fail("\nroost: ".join(errors))


# Project and context
#
# ctx says which VMs a command works on:
#   home           state folder of these VMs
#   shared         folder with the base images and the SSH key; the same as home, except in a test run
#   project        name of the project, recorded in each VM's folder
#   folder         where relative mount sources start, or None
#   nodes, fleets  roostInfo from lib/default.nix
#   mac_seeds      {VM name: what to derive its MACs from}, if not its name
#   closing        true once a test run is cleaning up, so that nothing boots any more

def state_folder():
    home = Path(os.environ.get("ROOST_HOME") or Path.home() / ".local/share/roost")
    if "," in str(home):
        raise Fail(f"krunkit can't handle a comma in the path {home}")
    return home


def find_project():
    """The project's (roost.nix file, flake reference); one of them is None."""
    if os.environ.get("ROOST_FILE"):
        file = Path(os.environ["ROOST_FILE"]).resolve()
        if not file.is_file():
            raise Fail(f"{file} does not exist")
        return file, None
    if os.environ.get("ROOST_FLAKE"):
        return None, os.environ["ROOST_FLAKE"]
    for folder in [Path.cwd(), *Path.cwd().parents]:
        if (folder / "roost.nix").is_file():
            return folder / "roost.nix", None
        if (folder / "flake.nix").is_file():
            return None, str(folder)
    raise Fail("no roost.nix or flake.nix here or in a parent folder (or set ROOST_FILE / ROOST_FLAKE)")


def load_context(home):
    file, flake = find_project()
    if file:
        folder = file.parent
        lib = f"(builtins.getFlake {json.dumps('path:' + os.environ['ROOST_SELF'])}).lib"
        outputs = f"({lib}.mkProject (/. + {json.dumps(str(file))})).legacyPackages.aarch64-darwin"
        ctx = SimpleNamespace(nix_args=["--impure", "--expr", outputs], nix_prefix="")
    else:
        path = Path(flake.removeprefix("path:")).expanduser()
        folder = path.resolve() if path.is_dir() else None
        ctx = SimpleNamespace(nix_args=[], nix_prefix=f"{flake}#")

    ctx.home = ctx.shared = home
    ctx.mac_seeds = {}
    ctx.closing = False
    ctx.folder = folder
    ctx.project = str(folder or flake)
    info = json.loads(nix(ctx, ["eval", "--json"], ["roostInfo"]))
    ctx.nodes, ctx.fleets = info["nodes"], info["fleets"]
    return ctx


def nix(ctx, cmd, outputs):
    cmd = [*NIX, *cmd, *ctx.nix_args, *(ctx.nix_prefix + o for o in outputs)]
    r = subprocess.run(cmd, stdin=DEVNULL, stdout=PIPE, text=True)
    if r.returncode:
        raise Fail("nix failed (see the error above)")
    return r.stdout.strip()


def build(ctx, names):
    """{name: the VM's folder in the Nix store}"""
    out = nix(ctx, ["build", "--no-link", "--print-out-paths"], [f'nodes."{n}"' for n in names])
    return {path.split("-roost-node-", 1)[1]: Path(path) for path in out.splitlines()}


def booted_config(ctx, name):
    """node.json of the config the VM was last booted with, which may differ from the project's."""
    return json.loads((ctx.home / name / "result/node.json").read_text())


@contextmanager
def lock(home, name):
    """Held while booting, stopping or deleting a VM: two krunkits on one disk would corrupt it.

    Names that start with a dot are roost's own locks."""
    path = home / "locks" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not name.startswith("."):
                say(f"waiting for another roost command on {name}...")
            fcntl.flock(f, fcntl.LOCK_EX)
        yield


def owner(ctx, name):
    return read(ctx.home / name / "project")


def check_owner(ctx, name):
    """VM names are shared by all projects on the Mac, so don't touch another project's VM."""
    if owner(ctx, name) not in (None, ctx.project):
        raise Fail(f"a VM named '{name}' already belongs to {owner(ctx, name)}. Use another name here, or if that "
                   f"project moved to this folder, put {ctx.project} in {ctx.home / name}/project")


# Processes: each VM is a process group led by vmnet-run, with vmnet-helper and krunkit in it.

def process_group(ctx, name):
    """The id of the VM's process group, or None if it isn't running."""
    pgid, folder = read(ctx.home / name / "pid"), str(ctx.home / name)
    if not pgid:
        return None
    ps = subprocess.run(["/bin/ps", "-axww", "-o", "pgid=,stat=,command="], stdout=PIPE, text=True).stdout
    for line in ps.splitlines():
        group, stat, command = (line.split(None, 2) + ["", ""])[:3]
        # Compare the command too: after a reboot the id may belong to something else.
        if group == pgid and not stat.startswith("Z") and (f"{folder}/disk.raw" in command or f" {folder} " in command):
            return int(pgid)
    return None


def running(ctx, name):
    return process_group(ctx, name) is not None


def wait_exit(ctx, name, seconds):
    deadline = time.monotonic() + seconds
    while running(ctx, name):
        if time.monotonic() > deadline:
            return False
        time.sleep(0.3)
    return True


def power_off(ctx, name):
    # Signal the whole group: if vmnet-run was killed, krunkit and vmnet-helper are orphans.
    pgid = process_group(ctx, name)
    if pgid:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(pgid, sig)
            except ProcessLookupError:
                break
            if wait_exit(ctx, name, 5):
                break
    (ctx.home / name / "pid").unlink(missing_ok=True)

    network = read(ctx.home / name / "network")
    if network:
        with lock(ctx.home, f".net-{network}"):
            if not attached(ctx, network):
                stop_switch(ctx, network)


def shut_down(ctx, name):
    if running(ctx, name):
        say(f"stopping {name}...")
        ssh_run(ctx, name, "sudo systemctl poweroff")
        if not wait_exit(ctx, name, 60):
            say(f"{name} did not shut down in 60s, powering it off")
    power_off(ctx, name)


# Private networks: one switch process per fleet, running while any of its VMs is.
# The caller of claim_switch and stop_switch holds the network's lock.

def fleet_of(ctx, name):
    return next((fleet for fleet, names in ctx.fleets.items() if name in names), None)


def attached(ctx, network):
    """Running VMs on a network, including those of other projects or no longer in this one."""
    return [f.parent.name for f in ctx.home.glob("*/network")
            if read(f) == network and running(ctx, f.parent.name)]


def switch_pid(ctx, network):
    folder = ctx.home / "net" / network
    pid = read(folder / "pid")
    if not pid:
        return None
    command = subprocess.run(["/bin/ps", "-ww", "-o", "command=", "-p", pid], stdout=PIPE, text=True).stdout
    return int(pid) if f"{folder}/sock" in command else None


def claim_switch(ctx, network):
    """Start the network's switch if needed, and return its socket."""
    vms = attached(ctx, network)
    foreign = [vm for vm in vms if owner(ctx, vm) != ctx.project]
    if foreign:
        raise Fail(f"the fleet name '{network}' is in use by {', '.join(foreign)} of {owner(ctx, foreign[0])}")
    folder = ctx.home / "net" / network
    sock = folder / "sock"
    if switch_pid(ctx, network):
        return sock
    if vms:
        # krunkit doesn't reconnect, so with a new switch these VMs would stay cut off.
        raise Fail(f"the private network of {network} died; stop {', '.join(vms)} first, then try again")

    libkrun_sock = ctx.home / "net/krun-net-99999-0.sock"
    for path in (sock, libkrun_sock):
        if len(str(path)) > MAX_SOCKET_PATH:
            raise Fail(f"{path} is too long for a socket (at most {MAX_SOCKET_PATH} characters): "
                       "use a shorter fleet name or ROOST_HOME")
    folder.mkdir(parents=True, exist_ok=True)
    sock.unlink(missing_ok=True)
    pid = spawn([sys.executable, "-I", SWITCH, sock], folder / "log")
    (folder / "pid").write_text(str(pid))
    for _ in range(50):
        if sock.is_socket():
            return sock
        time.sleep(0.1)
    raise Fail(f"the private network of {network} did not start (see {folder}/log)")


def stop_switch(ctx, network):
    pid = switch_pid(ctx, network)
    if pid:
        os.kill(pid, signal.SIGTERM)
    shutil.rmtree(ctx.home / "net" / network, ignore_errors=True)

    # libkrun never removes its own end of a connection.
    for sock in (ctx.home / "net").glob("krun-net-*.sock"):
        krunkit = sock.name.split("-")[2]
        if subprocess.run(["/bin/ps", "-p", krunkit], stdout=DEVNULL).returncode:
            sock.unlink(missing_ok=True)


def spawn(cmd, log, **env):
    with open(log, "w") as f:
        return subprocess.Popen(cmd, stdin=DEVNULL, stdout=f, stderr=STDOUT, start_new_session=True,
                                env={**os.environ, **env}).pid


# Addresses and SSH

def mac_address(ctx, name, nic=""):
    h = hashlib.sha256((ctx.mac_seeds.get(name, name) + nic).encode()).hexdigest()
    return ":".join(["02", *(h[i:i + 2] for i in range(0, 10, 2))])


def ip_address(ctx, name):
    static = ctx.nodes.get(name, {}).get("ip")
    if static:
        return static
    # macOS writes the MAC without leading zeros.
    hw_address = "1," + ":".join(f"{int(x, 16):x}" for x in mac_address(ctx, name).split(":"))
    for lease in re.findall(r"\{(.*?)\}", read(LEASES) or "", re.S):
        fields = dict(line.strip().split("=", 1) for line in lease.splitlines() if "=" in line)
        if fields.get("hw_address") == hw_address:
            return fields.get("ip_address")
    return None


def ssh_options(ctx, batch=True):
    options = ["IdentitiesOnly=yes", "StrictHostKeyChecking=no", "UserKnownHostsFile=/dev/null", "LogLevel=ERROR",
               "ConnectTimeout=3", "ServerAliveInterval=5"]
    if batch:
        options.append("BatchMode=yes")
    return ["-F", "/dev/null", "-i", str(ctx.shared / "id_ed25519"), *(a for o in options for a in ("-o", o))]


def ssh_command(ctx, name, *cmd, batch=True):
    return [SSH, *ssh_options(ctx, batch), "-l", user_name(), ip_address(ctx, name), *cmd]


def ssh_run(ctx, name, cmd, timeout=30):
    """(exit code, output). Exit code 255 means that SSH itself failed."""
    if not ip_address(ctx, name):
        return 255, "no address yet"
    try:
        r = subprocess.run(ssh_command(ctx, name, cmd), stdin=DEVNULL, stdout=PIPE, stderr=STDOUT, text=True,
                           errors="replace", timeout=max(timeout, 1))
        return r.returncode, r.stdout.strip()
    except subprocess.TimeoutExpired:
        return 255, "timed out"


def ssh_ok(ctx, name, cmd):
    return ssh_run(ctx, name, cmd)[0] == 0


def user_name():
    return os.environ.get("USER") or os.getlogin()


def need_running(ctx, name):
    if not running(ctx, name):
        raise Fail(f"{name} is not running (roost {name} up)")
    if not ip_address(ctx, name):
        raise Fail(f"{name} has no address yet")


# Booting

def base_image(ctx, image):
    """The image as a raw file. It can't stay in /nix: APFS clones only work within one volume."""
    base = ctx.shared / "images" / f"{Path(image).stem}.raw"
    base.parent.mkdir(parents=True, exist_ok=True)
    with lock(ctx.shared, ".image"):
        if not base.exists():
            say("converting the Ubuntu image (once)...")
            tmp = base.with_suffix(".tmp")
            run(["qemu-img", "convert", "-O", "raw", image, tmp], "converting the image")
            tmp.chmod(0o444)
            tmp.rename(base)
    return base


def grow(path, gib):
    path.touch()
    if path.stat().st_size < gib * GiB:
        os.truncate(path, gib * GiB)


def prepare_disks(ctx, name, node):
    folder = ctx.home / name
    disk = folder / "disk.raw"
    if not disk.exists():
        tmp = folder / "disk.tmp"
        tmp.unlink(missing_ok=True)
        run(["/bin/cp", "-c", base_image(ctx, node["image"]), tmp], "cloning the base image")
        tmp.chmod(0o644)
        tmp.rename(disk)
    # Every time, because libkrun shortens the file when the guest discards the end of the disk.
    grow(disk, node["diskGiB"])
    if node["dataGiB"]:
        grow(folder / "data.raw", node["dataGiB"])


def prepare_seed(ctx, name, templates):
    key = ctx.shared / "id_ed25519"
    with lock(ctx.shared, ".key"):
        if not key.exists():
            run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "roost", "-f", key], "ssh-keygen")
    values = {
        "@ROOST_USER@": user_name(),
        "@ROOST_SSH_KEY@": read(Path(f"{key}.pub")),
        "@ROOST_MAC@": mac_address(ctx, name),
        "@ROOST_PRIVATE_MAC@": mac_address(ctx, name, "/private"),
    }
    seed = ctx.home / name / "cloud-init"
    seed.mkdir(exist_ok=True)
    for template in templates.iterdir():
        text = template.read_text()
        for placeholder, value in values.items():
            text = text.replace(placeholder, value)
        (seed / template.name).write_text(text)
    iso = ctx.home / name / "seed.iso"
    iso.unlink(missing_ok=True)
    run(["xorriso", "-as", "mkisofs", "-V", "cidata", "-J", "-r", "-o", iso, seed], "making the seed ISO")


def mount_source(ctx, name, source):
    path = Path(source).expanduser()
    if not path.is_absolute():
        if not ctx.folder:
            raise Fail(f"{name}: mount source '{source}' is relative, but the project is not a local folder")
        path = ctx.folder / path
    path = path.resolve()
    if not path.is_dir():
        raise Fail(f"{name}: mount source {path} is not a folder on this Mac")
    if "," in str(path):
        raise Fail(f"{name}: krunkit can't share {path}: the path contains a comma")
    return path


def boot(ctx, name, out):
    """Start the VM from its folder in the Nix store. The caller holds the VM's lock."""
    if ctx.closing:
        raise Fail("the test is ending")
    folder = ctx.home / name
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "project").write_text(ctx.project + "\n")
    # Keeps the garbage collector away from what the VM uses.
    run(["nix-store", "--realise", out, "--add-root", folder / "result"], "nix-store")

    node = booted_config(ctx, name)
    # apt silently installs the newest packages if the date is in the future.
    if node["snapshot"] and node["snapshot"] > time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()):
        raise Fail(f"{name}: snapshot {node['snapshot']} is in the future")
    mounts = [mount_source(ctx, name, source) for source in node["mounts"]]
    prepare_disks(ctx, name, node)
    prepare_seed(ctx, name, out / "cloud-init")
    (folder / "console.log").unlink(missing_ok=True)

    def start(switch_socket):
        macs = [mac_address(ctx, name), mac_address(ctx, name, "/private")]
        cmd = [out / "bin/run", folder, *macs, switch_socket, *mounts]
        # libkrun puts a socket in TMPDIR; stop_switch cleans it up there.
        (folder / "pid").write_text(str(spawn(cmd, folder / "run.log", TMPDIR=str(ctx.home / "net"))))

    network = fleet_of(ctx, name)
    if network:
        # Locked until this VM counts as attached, or another one that stops now would stop the switch.
        with lock(ctx.home, f".net-{network}"):
            sock = claim_switch(ctx, network)
            (folder / "network").write_text(network)
            start(sock)
    else:
        (folder / "network").unlink(missing_ok=True)
        start("")


# Waiting

def poll(ctx, name, timeout, attempt, failure):
    """Call attempt(seconds left) until it returns something true, and return that."""
    deadline = time.monotonic() + timeout
    while True:
        result = attempt(deadline - time.monotonic())
        if result:
            return result
        if not running(ctx, name):
            log = ctx.home / name / "run.log"
            end = "\n".join((read(log) or "").splitlines()[-15:])
            raise Fail(f"{name} stopped while starting; the end of {log}:\n{end}")
        if time.monotonic() > deadline:
            raise Fail(f"{name}: {failure} after {timeout}s (see {ctx.home / name}/console.log)")
        time.sleep(0.5)


def wait_ready(ctx, name):
    # Check the MAC, because an old lease may point at an address that another VM has now.
    probe = f"grep -qx {mac_address(ctx, name)} /sys/class/net/*/address"
    poll(ctx, name, BOOT_TIMEOUT, lambda _: ssh_ok(ctx, name, probe), "no SSH")

    say(f"{name}: SSH is up at {ip_address(ctx, name)}, waiting for cloud-init...")

    def cloud_init(remaining):
        code, out = ssh_run(ctx, name, "sudo cloud-init status --wait --long", remaining)
        return None if code == 255 else (code, out.lstrip("."))

    code, out = poll(ctx, name, SETUP_TIMEOUT, cloud_init, "cloud-init is not done")
    if code == 2:
        say(f"{name}: warning, cloud-init finished with recoverable errors:\n{out}")
    elif code:
        raise Fail(f"{name}: cloud-init failed (see /var/log/cloud-init-output.log in the VM)\n{out}")
    if restart_if_asked(ctx, name):
        return wait_ready(ctx, name)
    wait_checks(ctx, name, "ready")
    say(f"{name} is ready ({ip_address(ctx, name)})")


def restart_if_asked(ctx, name):
    """Restart the VM if its setup left /run/roost-restart, for example to use another kernel."""
    def asked(_):
        code, out = ssh_run(ctx, name, "test ! -e /run/roost-restart || echo yes")
        return None if code else (out == "yes",)

    with lock(ctx.home, name):
        restart, = poll(ctx, name, BOOT_TIMEOUT, asked, "no SSH")
        if restart:
            # A guest can't restart itself, because krunkit exits instead.
            shut_down(ctx, name)
            say(f"booting {name} again to finish its setup...")
            boot(ctx, name, (ctx.home / name / "result").resolve())
        return restart


def wait_checks(ctx, name, key):
    for check in booted_config(ctx, name)[key]:
        say(f"{name}: waiting for: {check}")
        poll(ctx, name, READY_TIMEOUT, lambda _, check=check: ssh_ok(ctx, name, f"sudo sh -c {shlex.quote(check)}"),
             f"still failing: {check}")


def kubeconfig(ctx, name, address):
    """The VM's kubeconfig, for the server at address(port)."""
    path = booted_config(ctx, name)["kubeconfig"]
    if not path:
        raise Fail(f"{name} has no kubeconfig: only a Kubernetes server does")
    code, out = ssh_run(ctx, name, f"sudo cat {shlex.quote(path)}")
    if code:
        raise Fail(f"{name}: can't read {path}: {out}")

    def server(match):
        indent, port = match.groups()
        # The certificate covers the VM's name, not its address, which DHCP can change.
        return f"{indent}server: https://{address(int(port))}\n{indent}tls-server-name: {name}"
    return re.sub(r"^( *)server: https://.*:(\d+)$", server, out, flags=re.M)


# Test runs: each has its own state folder, r/<id>, with a run.json. The test driver holds a lock on
# the folder's "lock" file while it runs, so whatever isn't locked was left behind.

def create_run(shared, test, names):
    """Make the state folder of a new run. Returns (folder, open lock file, MAC seeds)."""
    with lock(shared, ".runs"):
        used = {slot for f in (shared / "r").glob("*/run.json") for slot in json.loads(f.read_text())["slots"]}
        # MACs are reused, because each new one takes one of the 98 DHCP addresses for an hour.
        slots = list(itertools.islice((n for n in itertools.count() if n not in used), len(names)))
        folder = shared / "r" / secrets.token_hex(3)
        folder.mkdir(parents=True)
        lock_file = lock_run(folder)
        (folder / "run.json").write_text(json.dumps({"test": test, "slots": slots}))
    return folder, lock_file, {name: f"{shared}/slot-{slot}" for name, slot in zip(names, slots, strict=True)}


def lock_run(folder):
    """The open lock file, or None if the run's driver is still there."""
    f = open(folder / "lock", "w")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return f
    except BlockingIOError:
        f.close()
        return None


def clean_run(folder, keep_logs=False):
    """Power off a run's VMs and delete its files. The caller holds the run's lock."""
    ctx = SimpleNamespace(home=folder)
    vms = [f.parent for f in folder.glob("*/project")]
    parallel([vm.name for vm in vms], lambda name: power_off(ctx, name))
    for network in list((folder / "net").glob("*/")):
        stop_switch(ctx, network.name)
    if not keep_logs:
        shutil.rmtree(folder, ignore_errors=True)
        return
    for vm in vms:
        delete_files(vm, lambda f: f.suffix == ".log")
    delete_files(folder, lambda f: f in vms or f.name in ("run.json", "lock"))
    info = json.loads((folder / "run.json").read_text())
    (folder / "run.json").write_text(json.dumps({**info, "slots": []}))


# Commands for one VM or a whole fleet

def cmd_up(ctx, names):
    stopped = [name for name in names if not running(ctx, name)]
    outs = build(ctx, stopped) if stopped else {}

    def up(name):
        with lock(ctx.home, name):
            if not running(ctx, name):
                if name not in outs:
                    raise Fail(f"{name} was stopped just now, try again")
                say(f"booting {name}...")
                boot(ctx, name, outs[name])
        wait_ready(ctx, name)

    parallel(names, up)
    fleet = fleet_of(ctx, names[0])
    if fleet is None or names == ctx.fleets[fleet]:
        parallel(names, lambda name: wait_checks(ctx, name, "fleetReady"))
    for name in names:
        notes = booted_config(ctx, name)["notes"]
        if notes:
            print(notes)


def cmd_stop(ctx, names):
    def stop(name):
        with lock(ctx.home, name):
            shut_down(ctx, name)
        say(f"{name} is stopped")
    parallel(names, stop)


def cmd_kill(ctx, names):
    def kill(name):
        with lock(ctx.home, name):
            power_off(ctx, name)
        say(f"{name} is powered off")
    parallel(names, kill)


def cmd_destroy(ctx, names, data=False):
    def destroy(name):
        folder = ctx.home / name
        with lock(ctx.home, name):
            if data or not (folder / "data.raw").exists():
                power_off(ctx, name)
                shutil.rmtree(folder, ignore_errors=True)
                say(f"destroyed {name}")
                return
            shut_down(ctx, name)
            delete_files(folder, lambda f: f.name in ("data.raw", "project"))
            say(f"destroyed {name}, kept its data disk (--data deletes it too)")
    parallel(names, destroy)


def cmd_rebuild(ctx, names, data=False):
    build(ctx, names)  # first, so that a broken config doesn't cost you the VM
    cmd_destroy(ctx, names, data)
    cmd_up(ctx, names)


def cmd_status(ctx, names):
    print(STATUS_ROW.format("VM", "STATE", "CPUS", "MEMORY", "IP", "PRIVATE IP", "DATA DISK"))
    for name in names:
        node, folder = ctx.nodes[name], ctx.home / name
        state, ip, data = "absent", None, ""
        if owner(ctx, name) not in (None, ctx.project):
            state, data = "conflict", f"the name is used by {owner(ctx, name)}"
        else:
            if running(ctx, name):
                state, ip = "running", ip_address(ctx, name)
            elif (folder / "disk.raw").exists():
                state = "stopped"
            if (folder / "data.raw").exists():
                st = (folder / "data.raw").stat()
                data = f"{round(st.st_size / GiB)}G ({st.st_blocks * 512 / GiB:.1f}G used)"
        print(STATUS_ROW.format(name, state, node["cpus"], f"{node['memory'] / 1024:g}G", ip or "-",
                                node["privateIp"] or "-", data))


def cmd_list(ctx):
    cmd_status(ctx, sorted(ctx.nodes))
    for folder in sorted(p.parent for p in ctx.home.glob("*/project")):
        name = folder.name
        if name not in ctx.nodes and owner(ctx, name) == ctx.project:
            state = "running" if running(ctx, name) else "orphan"
            print(STATUS_ROW.format(name, state, "-", "-", "-", "-",
                                    f"no longer in the project; delete it with: roost {name} destroy"))


def cmd_ssh_all(ctx, names, cmd):
    failed = []
    for name in names:
        print(f"== {name}", flush=True)
        need_running(ctx, name)
        if subprocess.run(ssh_command(ctx, name, *cmd), stdin=DEVNULL).returncode:
            failed.append(name)
    if failed:
        raise Fail(f"the command failed on {', '.join(failed)}")


# Commands for one VM

def cmd_ssh(ctx, name, cmd):
    need_running(ctx, name)
    os.execv(SSH, ssh_command(ctx, name, *cmd, batch=False))


def cmd_ip(ctx, name):
    need_running(ctx, name)
    print(ip_address(ctx, name))


def cmd_console(ctx, name):
    log = ctx.home / name / "console.log"
    if not log.exists():
        raise Fail(f"{name} has no console log yet (roost {name} up)")
    os.execv("/usr/bin/tail", ["tail", "-n", "100", "-F", str(log)])


def cmd_show(ctx, name):
    out = build(ctx, [name])[name]
    print(out)
    for f in ("cloud-init/user-data", "cloud-init/meta-data", "cloud-init/network-config", "bin/run", "node.json"):
        print(f"\n==> {f}\n{read(out / f)}")


def cmd_kubeconfig(ctx, name):
    need_running(ctx, name)
    print(kubeconfig(ctx, name, lambda port: f"{ip_address(ctx, name)}:{port}"))


def cmd_net(ctx, args):
    networks = sorted(d.name for d in (ctx.home / "net").glob("*") if d.is_dir())
    if args in ([], ["list"]):
        for network in networks:
            state = "running" if switch_pid(ctx, network) else "stopped"
            print(f"{network:<20} {state:<8} {', '.join(sorted(attached(ctx, network))) or 'no VMs'}")
    elif len(args) == 2 and args[0] == "stop":
        network = args[1]
        if network not in networks:
            raise Fail(f"no private network '{network}' (see: roost net)")
        with lock(ctx.home, f".net-{network}"):
            vms = attached(ctx, network)
            if vms:
                raise Fail(f"{network} is in use by {', '.join(vms)}; it stops with the last of them")
            stop_switch(ctx, network)
    else:
        raise Fail("usage: roost net [list | stop <fleet>]")


def cmd_runs(shared, args):
    folders = sorted((shared / "r").glob("*/"))
    if args in ([], ["list"]):
        for folder in folders:
            info = json.loads(read(folder / "run.json") or '{"test": "?", "slots": []}')
            with lock(shared, ".runs"):
                lock_file = lock_run(folder)
                state = "leftover" if lock_file else "running"
                if lock_file:
                    lock_file.close()
            ctx = SimpleNamespace(home=folder)
            vms = [f.parent.name for f in sorted(folder.glob("*/pid")) if running(ctx, f.parent.name)]
            print(f"{folder.name:<8} {state:<9} {info['test']:<20} {', '.join(vms) or 'only logs in ' + str(folder)}")
    elif args[0] == "clean" and len(args) <= 2:
        if args[1:] and args[1] not in [f.name for f in folders]:
            raise Fail(f"no test run '{args[1]}' (see: roost runs)")
        for folder in folders:
            if args[1:] and folder.name != args[1]:
                continue
            with lock(shared, ".runs"):
                lock_file = lock_run(folder)
                if lock_file:
                    clean_run(folder)
                    lock_file.close()
            say(f"deleted run {folder.name}" if lock_file else f"run {folder.name} is still running, left it alone")
    else:
        raise Fail("usage: roost runs [list | clean [<id>]]")


VM_COMMANDS = {"ip": cmd_ip, "console": cmd_console, "show": cmd_show, "kubeconfig": cmd_kubeconfig}
FLEET_COMMANDS = {"up": cmd_up, "stop": cmd_stop, "kill": cmd_kill, "status": cmd_status}
DATA_COMMANDS = {"destroy": cmd_destroy, "rebuild": cmd_rebuild}


def check_usage(target, cmd, args):
    commands = ["ssh", *FLEET_COMMANDS, *DATA_COMMANDS, *VM_COMMANDS]
    if cmd not in commands:
        raise Fail(f"unknown command '{cmd}' (commands: {' '.join(commands)})")
    if cmd in DATA_COMMANDS and args not in ([], ["--data"]):
        raise Fail(f"usage: roost {target} {cmd} [--data]")
    if cmd not in DATA_COMMANDS and cmd != "ssh" and args:
        raise Fail(f"roost {target} {cmd} takes no arguments")
    if target.startswith("@") and cmd in VM_COMMANDS:
        raise Fail(f"{cmd} works on one VM, not on a fleet")


def resolve(ctx, target, cmd):
    """The VMs that a target stands for."""
    if target.startswith("@"):
        if target[1:] not in ctx.fleets:
            raise Fail(f"no fleet '{target[1:]}' in {ctx.project} (fleets: {', '.join(sorted(ctx.fleets)) or 'none'})")
        return ctx.fleets[target[1:]]
    # A VM that was removed from the project can still be cleaned up.
    orphan = owner(ctx, target) == ctx.project and cmd in ("stop", "kill", "destroy")
    if target not in ctx.nodes and not orphan:
        raise Fail(f"no VM '{target}' in {ctx.project} (VMs: {', '.join(sorted(ctx.nodes)) or 'none'})")
    return [target]


def main(argv):
    if not argv or argv[0] in ("-h", "--help", "help"):
        print(USAGE)
        return
    home = state_folder()
    if argv[0] == "net":
        cmd_net(SimpleNamespace(home=home), argv[1:])
        return
    if argv[0] == "runs":
        cmd_runs(home, argv[1:])
        return
    if argv == ["list"]:
        cmd_list(load_context(home))
        return

    target, cmd, args = argv[0], argv[1] if len(argv) > 1 else "status", argv[2:]
    check_usage(target, cmd, args)
    ctx = load_context(home)
    names = resolve(ctx, target, cmd)
    if cmd not in ("status", "show"):
        for name in names:
            check_owner(ctx, name)

    if cmd == "ssh":
        if args[:1] == ["--"]:
            args = args[1:]
        if not target.startswith("@"):
            cmd_ssh(ctx, target, args)
        elif args:
            cmd_ssh_all(ctx, names, args)
        else:
            raise Fail(f"usage: roost {target} ssh -- <command>")
    elif cmd in VM_COMMANDS:
        VM_COMMANDS[cmd](ctx, target)
    elif cmd in DATA_COMMANDS:
        DATA_COMMANDS[cmd](ctx, names, data=bool(args))
    else:
        FLEET_COMMANDS[cmd](ctx, names)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Fail as e:
        sys.exit(f"roost: {e}")
    except KeyboardInterrupt:
        sys.exit(130)
