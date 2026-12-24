"""The test driver behind lib.mkTest: boots a run's own VMs, runs the testScript and cleans up.

usage: roost_test.py <config.json from lib/test.nix> [--keep]
"""
import json
import os
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import traceback
from contextlib import contextmanager
from pathlib import Path
from subprocess import DEVNULL, PIPE
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).parent))  # python3 -I leaves this folder out
import roost
from roost import Fail, say

TIMEOUT = 900


def execute(argv, timeout, show=False):
    """(exit code, stdout, stderr). With show, output goes to the terminal as it arrives, and stderr is None."""
    deadline = time.monotonic() + timeout
    # In a process group of its own, so that everything a command started can be killed.
    process = subprocess.Popen(argv, stdin=DEVNULL, stdout=PIPE, stderr=None if show else PIPE,
                               text=True, errors="replace", start_new_session=True)
    timer = threading.Timer(timeout, kill_group, [process])
    timer.start()
    try:
        if show:
            lines = []
            for line in process.stdout:
                print(line, end="", flush=True)
                lines.append(line)
            out, err = "".join(lines), None
            process.wait()
        else:
            out, err = process.communicate()
    finally:
        timer.cancel()
        if process.returncode is None:
            kill_group(process)
    if process.returncode == -signal.SIGKILL and time.monotonic() >= deadline:
        raise Fail(f"timed out after {timeout:.0f}s: {argv[-1]}")
    return process.returncode, out, err


def kill_group(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass  # already gone; macOS reports a group of zombies as a permission error


def bash(cmd, env):
    variables = [f"{key}={value}" for key, value in (env or {}).items()]
    return ["/usr/bin/env", *variables, "bash", "-c", f"set -euo pipefail; {cmd}"]


class Host:
    """The Mac. Commands run in the folder where the test was started."""
    name = "host"
    show_output = True
    connection_failed = None  # exit code

    def argv(self, cmd, env):
        return bash(cmd, env)

    def execute(self, cmd, env=None, timeout=TIMEOUT):
        """(exit code, stdout)"""
        say(f"{self.name}: {cmd}")
        return execute(self.argv(cmd, env), timeout)[:2]

    def succeed(self, cmd, env=None, timeout=TIMEOUT):
        say(f"{self.name}: {cmd}")
        code, out, err = execute(self.argv(cmd, env), timeout, self.show_output)
        if code:
            raise Fail(f"{self.name}: exit code {code} from: {cmd}\n{'' if self.show_output else out + err}".rstrip())
        return out

    def fail(self, cmd, env=None, timeout=TIMEOUT):
        say(f"{self.name}: must fail: {cmd}")
        code, out, _ = execute(self.argv(cmd, env), timeout)
        if code == 0:
            raise Fail(f"{self.name}: this should have failed: {cmd}\n{out}".rstrip())
        if code == self.connection_failed:
            raise Fail(f"{self.name}: no SSH connection, or exit code {code} from: {cmd}")
        return out

    def wait_until_succeeds(self, cmd, env=None, timeout=TIMEOUT):
        say(f"{self.name}: waiting for: {cmd}")
        deadline = time.monotonic() + timeout
        output = ""
        while time.monotonic() < deadline:
            argv = self.argv(cmd, env)
            try:
                code, out, err = execute(argv, deadline - time.monotonic())
            except Fail:
                break
            if code == 0:
                return out
            output = out + err
            time.sleep(1)
        raise Fail(f"{self.name}: still failing after {timeout}s: {cmd}\n{output}".rstrip())


class Node(Host):
    """A VM. Commands run as root."""
    show_output = False
    connection_failed = 255

    def __init__(self, ctx, name):
        self.ctx = ctx
        self.name = name

    def argv(self, cmd, env):
        self.need_running()
        return roost.ssh_command(self.ctx, self.name, "sudo " + shlex.join(bash(cmd, env)))

    def need_running(self):
        if not roost.running(self.ctx, self.name):
            raise Fail(f"{self.name} is not running")

    def start(self):
        """Boot, and return when the VM is ready."""
        with roost.lock(self.ctx.home, self.name):
            if self.ctx.closing:
                raise Fail("the test is ending")
            if not roost.running(self.ctx, self.name):
                say(f"booting {self.name}...")
                roost.boot(self.ctx, self.name, Path(self.ctx.nodes[self.name]["out"]))
        roost.wait_ready(self.ctx, self.name)

    def stop(self):
        for name, port in list(self.ctx.tunnels):
            if name == self.name:
                self.ctx.tunnels.pop((name, port))[0].kill()
        with roost.lock(self.ctx.home, self.name):
            roost.shut_down(self.ctx, self.name)

    def wait_for_unit(self, unit, timeout=TIMEOUT):
        say(f"{self.name}: waiting for unit {unit}")
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            _, out, _ = execute(self.argv(f"systemctl is-active {shlex.quote(unit)}", None), 30)
            state = out.strip()
            if state == "active":
                return
            if state == "failed":
                log = execute(self.argv(f"journalctl -b -n 20 --no-pager -u {shlex.quote(unit)}", None), 30)[1]
                raise Fail(f"{self.name}: unit {unit} failed\n{log}".rstrip())
            time.sleep(1)
        raise Fail(f"{self.name}: unit {unit} is not active after {timeout}s")

    def wait_for_open_port(self, port, timeout=TIMEOUT):
        self.wait_until_succeeds(f"true < /dev/tcp/localhost/{port}", timeout=timeout)

    def copy_to(self, source, target):
        """Copy a file or folder from the Mac. target is the path of the copy itself."""
        tmp, target = self.temporary_path(), shlex.quote(str(target))
        self.scp(Path(source).absolute(), self.remote(tmp))
        self.succeed(f'mkdir -p "$(dirname {target})"; cp -rT {tmp} {target}; rm -rf {tmp}')

    def copy_from(self, source, target):
        """Copy a file or folder to the Mac. target is the path of the copy itself."""
        tmp, target = self.temporary_path(), Path(target)
        self.succeed(f'cp -rL {shlex.quote(str(source))} {tmp}; chown -R "$SUDO_USER" {tmp}')
        local = self.ctx.home / Path(tmp).name
        self.scp(self.remote(tmp), local)
        self.succeed(f"rm -rf {tmp}")
        target.parent.mkdir(parents=True, exist_ok=True)
        if local.is_dir():
            shutil.copytree(local, target, dirs_exist_ok=True)
            shutil.rmtree(local)
        else:
            shutil.copy(local, target)
            local.unlink()

    def temporary_path(self):
        return f"/tmp/roost-{os.urandom(4).hex()}"

    def remote(self, path):
        return f"{roost.user_name()}@{roost.ip_address(self.ctx, self.name)}:{path}"

    def scp(self, source, target):
        self.need_running()
        code, _, err = execute(["/usr/bin/scp", "-r", *roost.ssh_options(self.ctx), source, target], TIMEOUT)
        if code:
            raise Fail(f"{self.name}: copying {source} to {target} failed\n{err}".rstrip())

    def forward(self, port):
        """A port on 127.0.0.1 of the Mac that leads to this port of the VM."""
        tunnel = self.ctx.tunnels.get((self.name, port))
        if tunnel and tunnel[0].poll() is None:
            return tunnel[1]
        self.need_running()
        for _ in range(5):  # something else can take the free port before ssh does
            with socket.create_server(("127.0.0.1", 0)) as s:
                local = s.getsockname()[1]
            # cat ends with our end of the pipe, so the tunnel can't outlive this process.
            ssh = roost.ssh_command(self.ctx, self.name, "echo ready; exec cat")
            ssh[1:1] = ["-o", "ExitOnForwardFailure=yes", "-L", f"127.0.0.1:{local}:localhost:{port}"]
            process = subprocess.Popen(ssh, stdin=PIPE, stdout=PIPE)
            if process.stdout.readline():
                self.ctx.tunnels[self.name, port] = process, local
                return local
        raise Fail(f"{self.name}: can't forward port {port}")

    def kubeconfig(self):
        """Path of a kubeconfig that reaches this server through a tunnel."""
        self.need_running()
        return self.write_kubeconfig(lambda port: f"127.0.0.1:{self.forward(port)}")

    def write_kubeconfig(self, address):
        path = self.ctx.home / f"{self.name}.kubeconfig"
        path.write_text(roost.kubeconfig(self.ctx, self.name, address))
        path.chmod(0o600)
        return str(path)


@contextmanager
def subtest(name):
    say(f"subtest: {name}")
    started = time.monotonic()
    try:
        yield
    except Exception:
        say(f"subtest failed: {name}")
        raise
    say(f"subtest passed: {name} ({time.monotonic() - started:.1f}s)")


def report(error, script):
    lines = [f for f in traceback.extract_tb(error.__traceback__) if f.filename == script]
    for frame in lines:
        say(f"testScript line {frame.lineno}: {frame.line}")
    say(str(error) if isinstance(error, Fail) else f"{type(error).__name__}: {error}")


def save_logs(ctx):
    """Next to the console log in each VM's folder, which cleaning up keeps after a failure."""
    def save(name):
        for file, cmd in (("journal.log", "journalctl -b -p warning --no-pager"),
                          ("cloud-init-output.log", "cat /var/log/cloud-init-output.log")):
            code, out = roost.ssh_run(ctx, name, f"sudo {cmd}")
            if code != 255:
                (ctx.home / name / file).write_text(out + "\n")
    roost.parallel([name for name in ctx.nodes if roost.running(ctx, name)], save)


def show_kept(ctx, nodes, roost_command):
    say("kept the VMs. To look around:")
    for name, node in nodes.items():
        if roost.running(ctx, name) and roost.ip_address(ctx, name):
            print(f"  {shlex.join(roost.ssh_command(ctx, name, batch=False))}  # {name}")
            if roost.booted_config(ctx, name)["kubeconfig"]:
                address = roost.ip_address(ctx, name)
                path = node.write_kubeconfig(lambda port, address=address: f"{address}:{port}")
                print(f"  export KUBECONFIG={shlex.quote(path)}")
    print(f"To delete them:\n  {roost_command} runs clean {ctx.home.name}", flush=True)


def clean_up(ctx, keep_logs):
    ctx.closing = True
    for name in ctx.nodes:
        with roost.lock(ctx.home, name):
            pass  # an interrupted start_all may still be booting this VM in a thread
    roost.clean_run(ctx.home, keep_logs)


def interrupt(signum, _):
    ignore_signals()
    sys.exit(128 + signum)


def ignore_signals():
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        # Not SIG_IGN, which child processes would inherit: they would survive being stopped.
        signal.signal(signum, lambda *_: None)


def main(argv):
    config = json.loads(Path(argv[0]).read_text())
    if argv[1:] not in ([], ["--keep"]):
        raise Fail(f"usage: {config['name']} [--keep]")
    keep = argv[1:] == ["--keep"]
    try:
        script = compile(Path(config["testScript"]).read_text(), config["testScript"], "exec")
    except SyntaxError as e:
        raise Fail(f"testScript line {e.lineno}: {e.msg}") from None

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, interrupt)
    shared = roost.state_folder()
    home, lock_file, mac_seeds = roost.create_run(shared, config["name"], list(config["nodes"]))
    ctx = SimpleNamespace(home=home, shared=shared, folder=Path.cwd(), project=f"test {config['name']}",
                          nodes=config["nodes"], fleets=config["fleets"], mac_seeds=mac_seeds,
                          tunnels={}, closing=False)
    nodes = {name: Node(ctx, name) for name in ctx.nodes}

    def start_all():
        roost.parallel(ctx.nodes, lambda name: nodes[name].start())
        roost.parallel(ctx.nodes, lambda name: roost.wait_checks(ctx, name, "fleetReady"))

    scope = {"__name__": "testScript", "host": Host(), "nodes": nodes, "start_all": start_all, "subtest": subtest,
             **{name.replace("-", "_"): node for name, node in nodes.items()}}
    say(f"test {config['name']}, run {home.name}")
    passed, interrupted = False, True
    try:
        try:
            exec(script, scope)
            passed = True
        except Exception as e:
            report(e, config["testScript"])
            save_logs(ctx)
        interrupted = False
    finally:
        ignore_signals()
        if keep and not interrupted:
            show_kept(ctx, nodes, config["roost"])
        else:
            say("cleaning up...")
            clean_up(ctx, keep_logs=not passed and not interrupted)
        lock_file.close()

    if not passed:
        raise Fail(f"test {config['name']} failed, logs are in {home}")
    say(f"test {config['name']} passed")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Fail as e:
        sys.exit(f"roost: {e}")
