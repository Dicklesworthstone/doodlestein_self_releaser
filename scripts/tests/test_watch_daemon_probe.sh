#!/usr/bin/env bash
# The watch daemon runs each bounded step (preflight, GitHub checks, recovery
# requests, notifications) through `watch_daemon.py probe`. The probe starts
# the step in its own process group under an anchor process and, when the step
# is done, retires the whole group while the anchor's unreaped PID still pins
# the group ID. By then the anchor has usually exited, so the group may hold
# nothing but its zombie. Linux delivers killpg to such a group; macOS refuses
# it with EPERM. The probe reported that refusal as its own error (status 4,
# "Operation not permitted") in place of the step's status, so on a Mac every
# daemon step failed, starting with the watcher's preflight. Separately, a
# caller that left SIGCHLD ignored made Linux reap the probe's children by
# itself, and every step then read as status 0.
#
# Real probe processes and supervisor pipes; the steps are small programs.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
if ! command -v python3 >/dev/null 2>&1; then
    printf 'SKIP: the watch probe checks require python3\n'
    exit 0
fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-wd-probe.XXXXXXXX") || exit 1
printf 'Evidence: %s\n' "$WORK"
python3 -I - "$ROOT" "$WORK" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root, work = map(Path, sys.argv[1:])
daemon = root / "src" / "watch_daemon.py"
checks = failures = 0


def check(label, condition, detail=""):
    global checks, failures
    checks += 1
    if condition:
        print(f"ok {checks} - {label}", flush=True)
    else:
        failures += 1
        print(f"not ok {checks} - {label}" + (f" ({detail})" if detail else ""), flush=True)


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    try:
        state = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
    except (OSError, IndexError):
        return True
    return state != "Z"


def wait_for(predicate, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.05)
    return predicate()


# What this platform does with a group whose only member is an exited,
# unreaped leader: the state the probe's retirement signals meet. Signal 0
# delivers nothing. The leader's exit is observed through a pipe it held,
# without reaping it.
exit_read, exit_write = os.pipe()
leader = subprocess.Popen([sys.executable, "-c", ""], pass_fds=(exit_write,), start_new_session=True)
os.close(exit_write)
while os.read(exit_read, 1):
    pass
os.close(exit_read)
try:
    os.killpg(leader.pid, 0)
    outcome = "delivered"
except OSError as error:
    outcome = type(error).__name__
leader.wait()
print(f"# {sys.platform}: killpg of a group holding only an unreaped, exited leader -> {outcome}", flush=True)

# The supervisor descriptors the daemon hands its watcher: silent pipes whose
# write ends stay open for as long as the supervisor lives.
lifetime_read, lifetime_write = os.pipe()
cancel_read, cancel_write = os.pipe()
environment = dict(os.environ, DSR_WATCH_DAEMON_LIFETIME_FD=str(lifetime_read),
                   DSR_WATCH_DAEMON_CANCEL_READ_FD=str(cancel_read))
for name in ("BASH_ENV", "ENV"):
    environment.pop(name, None)


def probe(label, step, timeout=20, preexec_fn=None):
    output = work / (label + ".out")
    with open(output, "wb") as destination:
        finished = subprocess.run(
            [sys.executable, str(daemon), "probe", "--parent", str(os.getpid()),
             "--timeout", str(timeout), "--"] + step,
            stdin=subprocess.DEVNULL, stdout=destination, stderr=subprocess.PIPE,
            env=environment, pass_fds=(lifetime_read, cancel_read), timeout=timeout + 30,
            preexec_fn=preexec_fn)
    return finished.returncode, output.read_bytes(), finished.stderr.decode("utf-8", "replace").strip()


rc, output, errors = probe("success", [sys.executable, "-c", "print('probe step output')"])
check("a finished step keeps its status and output through group retirement",
      rc == 0 and output == b"probe step output\n" and errors == "",
      f"status {rc}, output {output!r}, stderr {errors!r}")

rc, output, errors = probe("failure", [sys.executable, "-c", "raise SystemExit(7)"])
check("a failing step's own status is returned", rc == 7 and errors == "",
      f"status {rc}, stderr {errors!r}")

# A step that leaves a live descendant in its group: retirement must still
# reach it, so tolerating the refusal must not skip signals to live members.
pid_file = work / "descendant.pid"
descendant = ("import subprocess, sys\n"
              "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
              "open(sys.argv[1], 'w').write(str(child.pid))\n")
rc, output, errors = probe("descendant", [sys.executable, "-c", descendant, str(pid_file)])
check("a step that leaves a live descendant still returns its status", rc == 0 and errors == "",
      f"status {rc}, stderr {errors!r}")
try:
    descendant_pid = int(pid_file.read_text())
except (OSError, ValueError):
    descendant_pid = None
stopped = descendant_pid is not None and wait_for(lambda: not alive(descendant_pid))
check("group retirement stops the step's live descendant", stopped,
      "no descendant recorded" if descendant_pid is None else f"pid {descendant_pid} still alive")
if descendant_pid is not None and not stopped:
    os.kill(descendant_pid, signal.SIGKILL)

# A caller can start dsr with SIGCHLD ignored; that survives Bash and exec into
# the probe. Linux then reaps the probe's children by itself, so the anchor's
# wait for the step finds no status (it read as 0) and the anchor leaves no
# zombie to hold the group ID. Only the probe starts with SIGCHLD ignored here
# (an ignored disposition survives exec); this process keeps reaping normally.
def ignore_sigchld():
    signal.signal(signal.SIGCHLD, signal.SIG_IGN)


rc, output, errors = probe(
    "ignored-sigchld",
    [sys.executable, "-c", "import signal; print(int(signal.getsignal(signal.SIGCHLD))); raise SystemExit(7)"],
    preexec_fn=ignore_sigchld)
check("a step's own status survives a caller that ignores SIGCHLD", rc == 7 and errors == "",
      f"status {rc}, stderr {errors!r}")
check("the probe restores the default SIGCHLD before starting the step", output == b"0\n",
      f"step saw SIGCHLD {output!r} (0 is the default, 1 is ignored)")

for descriptor in (lifetime_read, lifetime_write, cancel_read, cancel_write):
    os.close(descriptor)
print(f"{checks} checks, {failures} failures", flush=True)
raise SystemExit(1 if failures else 0)
PY
