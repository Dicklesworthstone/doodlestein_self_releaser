#!/usr/bin/env bash
# Real public watch processes, Unix IPC and locks; external endpoints are fixtures.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
ROOT="${DSR_TEST_ROOT:-$ROOT}"
for dependency in bash python3 jq yq; do
    command -v "$dependency" >/dev/null 2>&1 || {
        printf 'SKIP: watch daemon integration requires %s\n' "$dependency"
        exit 0
    }
done
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsr-wd-test.XXXXXXXX") || exit 1
printf 'Evidence: %s\n' "$WORK"
python3 - "$ROOT" "$WORK" <<'PY'
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets
import signal
import stat
import subprocess
import sys
import time

root, work = map(Path, sys.argv[1:])
passed = failed = sequence = 0
cases, live, victims = [], [], []
fixture = work / "fixture"
fixture.mkdir()
base = os.environ.copy()
base.update(DSR_WATCH_TEST_ROOT=str(root), NO_COLOR="1", GH_API_TIMEOUT="3", GH_MAX_RETRIES="1",
            GH_RETRY_DELAY="0", DSR_GH_TOKEN="", GH_TOKEN="", GITHUB_TOKEN="",
            PATH=str(fixture) + os.pathsep + base["PATH"])


def check(label, condition):
    global passed, failed
    if condition:
        passed += 1
        print("PASS: " + label, flush=True)
    else:
        failed += 1
        print("FAIL: " + label, flush=True)


def wait_for(predicate, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate(): return True
        time.sleep(0.04)
    return bool(predicate())


def alive(pid):
    try: os.kill(pid, 0)
    except (ProcessLookupError, TypeError): return False
    process = Path(f"/proc/{pid}/stat")
    if process.exists():
        try:
            if process.read_text().rsplit(")", 1)[1].split()[0] == "Z": return False
        except OSError: return False
    return True


def read_json(path, default=None):
    try: return json.loads(path.read_text())
    except (OSError, ValueError): return default


def records(case, command):
    try: entries = [json.loads(line) for line in (case / "calls.jsonl").read_text().splitlines()]
    except FileNotFoundError: return []
    return [entry for entry in entries if entry.get("command") == command]


def inventory(directory, fifo_traffic=False):
    result = {}
    for path in sorted(directory.rglob("*")):
        info = path.lstat()
        digest = hashlib.sha256(path.read_bytes()).hexdigest() if stat.S_ISREG(info.st_mode) else None
        relative = str(path.relative_to(directory))
        # POSIX updates FIFO timestamps when a request/reply is transferred.
        # Keep their type/mode/inode checks and every durable-state timestamp.
        ipc = fifo_traffic and stat.S_ISFIFO(info.st_mode) and relative in (
            "watch-daemon/control.fifo", "watch-daemon/reply.fifo")
        result[relative] = (info.st_mode, info.st_ino, None if ipc else info.st_mtime_ns, digest)
    return result


def unlocked(path):
    if not path.exists(): return True
    try:
        with path.open("ab") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(stream, fcntl.LOCK_UN)
        return True
    except BlockingIOError: return False


def state_dir(case): return case / "state"
def daemon_dir(case): return state_dir(case) / "watch-daemon"


def environment(case, **extra):
    return base | {"DSR_WATCH_TEST_CASE": str(case), "HOME": str(case / "home"),
        "DSR_CONFIG_DIR": str(case / "config"), "DSR_STATE_DIR": str(state_dir(case)),
        "DSR_CACHE_DIR": str(case / "cache"), "XDG_CONFIG_HOME": str(case / "xdg-config"),
        "XDG_STATE_HOME": str(case / "xdg-state"), "XDG_CACHE_HOME": str(case / "xdg-cache")} | extra


def new_case(label, throttled=False):
    case = work / label
    for relative in ("home", "config/repos.d", "state", "cache"):
        (case / relative).mkdir(parents=True)
    (case / "config/config.yaml").write_text("threshold_seconds: 600\n")
    for name in ("ntm", "rch"):
        (case / f"config/repos.d/{name}.yaml").write_text(
            f"tool_name: {name}\nrepo: example/{name}\nworkflow: .github/workflows/release.yml\n")
    run = {"run_id": 12345, "repo": "example/ntm", "tool": "ntm", "head_branch": "v1.2.3",
        "head_sha": "1" * 40, "run_attempt": 1, "workflow_id": 17,
        "workflow_path": ".github/workflows/release.yml", "threshold_seconds": 600, "event": "push"}
    (case / "check.json").write_text(json.dumps({"details": {"throttled": [run] if throttled else []}}) + "\n")
    (case / "upstream.json").write_text(json.dumps({"id": 12345, "repository": {"full_name": "example/ntm"},
        "head_branch": "v1.2.3", "head_sha": "1" * 40, "status": "queued", "run_attempt": 1,
        "workflow_id": 17, "event": "push", "path": ".github/workflows/release.yml", "conclusion": None,
        "created_at": "2020-01-01T00:00:00Z", "updated_at": "2020-01-01T00:00:00Z", "run_started_at": None}) + "\n")
    cases.append(case)
    return case


def retain_pending(case):
    payload = {"ref": "refs/tags/v1.2.3"}
    digest = hashlib.sha256((json.dumps(payload, sort_keys=True, separators=(",", ":")) + "\n").encode()).hexdigest()
    pending = {"tool": "ntm", "repo": "example/ntm", "version": "v1.2.3", "head_sha": "1" * 40,
        "isolate_source": True, "queued_epoch": 1, "workflow_path": ".github/workflows/release.yml",
        "workflow_id": 17, "run_attempt": 1,
        "workflow_event": {"event": "push", "payload": payload, "payload_sha256": digest}}
    path = state_dir(case) / "triggered.json"
    path.write_text(json.dumps({"schema_version": 2, "runs": {}, "attempts": {},
        "pending": {"12345": pending}, "last_check": None}) + "\n")
    return path.read_bytes()


(fixture / "boundary.py").write_text(r'''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
from pathlib import Path
case = Path(os.environ["DSR_WATCH_TEST_CASE"])
command, args = sys.argv[1], sys.argv[2:]
entry = {"command": command, "args": args, "pid": os.getpid(), "ppid": os.getppid(),
         "session": os.getsid(0), "stdin_mode": os.fstat(0).st_mode, "time": time.time()}
fd = os.open(case / "calls.jsonl", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
os.write(fd, (json.dumps(entry) + "\n").encode()); os.close(fd)
if command in ("doctor", "check") and os.environ.get("DSR_WATCH_TEST_BLOCK") == command:
    heartbeat = case / (command + ".heartbeat")
    child = subprocess.Popen([sys.executable, "-c", "import pathlib,sys,time\np=pathlib.Path(sys.argv[1]); end=time.monotonic()+30\nwhile time.monotonic()<end:\n p.write_text(str(time.time_ns())); time.sleep(0.04)", str(heartbeat)])
    (case / (command + ".descendant")).write_text(str(child.pid))
    deadline = time.monotonic() + 30
    while not (case / (command + ".release")).exists():
        if time.monotonic() > deadline: raise SystemExit(98)
        time.sleep(0.04)
if command == "doctor": raise SystemExit(int(os.environ.get("DSR_WATCH_TEST_DOCTOR_STATUS", "0")))
if command == "check":
    if (case / "halt").exists(): raise SystemExit(5)
    value = json.loads((case / "check.json").read_text())
    print(json.dumps(value)); raise SystemExit(1 if value["details"]["throttled"] else 0)
if command == "webhook": raise SystemExit(0)
if command in ("notification", "notification-apple"):
    title = args[0] if command == "notification" else args[-1].rsplit(' with title "', 1)[-1][:-1]
    stage = {"Throttle detected": "throttled", "Fallback started": "started"}.get(title, "")
    if stage and os.environ.get("DSR_WATCH_TEST_NOTIFICATION") == stage:
        heartbeat = case / "notification.heartbeat"
        child = subprocess.Popen([sys.executable, "-c", "import pathlib,sys,time\np=pathlib.Path(sys.argv[1]); end=time.monotonic()+35\nwhile time.monotonic()<end and not (p.parent/'notification.release').exists():\n p.write_text(str(time.time_ns())); time.sleep(0.04)", str(heartbeat)])
        (case / "notification.descendant").write_text(str(child.pid))
        deadline = time.monotonic() + 35
        while not (case / "notification.release").exists():
            if time.monotonic() > deadline: raise SystemExit(98)
            time.sleep(0.04)
        child.wait(timeout=3)
    raise SystemExit(int(os.environ.get("DSR_WATCH_TEST_NOTIFICATION_STATUS", "0")))
if command == "fallback":
    (case / "fallback.started").write_text(json.dumps({"pid": os.getpid(), "args": args}))
    def stopped(number, frame):
        (case / "fallback.signalled").write_text(str(number)); raise SystemExit(128 + number)
    for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT): signal.signal(number, stopped)
    deadline = time.monotonic() + 45
    while not (case / "fallback.release").exists():
        if time.monotonic() > deadline: raise SystemExit(98)
        time.sleep(0.04)
    tool = args[args.index("fallback") + 1]
    def option(name): return args[args.index(name) + 1]
    admission = json.loads(option("--watch-admission"))
    prerelease, draft, version = "--prerelease" in args, "--draft" in args, option("--version")
    post_release = {"update_formulas": "--update-formulas" in args,
        "verify_upgrade": "--verify-upgrade" in args,
        "upgrade_all_hosts": "--verify-upgrade-all-hosts" in args,
        "upgrade_hosts": sorted(set(option("--verify-upgrade-host").split(","))) if "--verify-upgrade-host" in args else [],
        "upgrade_platforms": sorted(set(option("--verify-upgrade-platform").split(","))) if "--verify-upgrade-platform" in args else []}
    details = {"tool": tool, "repo": admission["repo"], "version": version,
        "expected_sha": option("--expected-sha"), "output_dir": option("--output-dir"),
        "run_id": os.environ["DSR_RUN_ID"], "build_only": False, "watch_admission": admission,
        "parallel_jobs": int(option("--jobs")), "prerelease_requested": prerelease, "prerelease": prerelease,
        "draft_requested": draft, "post_release_requested": post_release,
        "phase": "complete", "phases": {"release": "success"},
        "release": {"repo": admission["repo"], "tag": version, "id": 9, "draft": draft, "prerelease": prerelease}}
    print(json.dumps({"command": "fallback", "status": "success", "exit_code": 0, "details": details}), flush=True)
    (case / "fallback.finished").write_text("completed\n"); raise SystemExit(0)
if command == "watch": raise SystemExit(0)
raise SystemExit(99)
''')
driver = fixture / "dsr-watch-fixture"
driver.write_text('''#!/usr/bin/env bash
set -uo pipefail
selected=""
for argument in "$@"; do
  case "$argument" in doctor|check|fallback|watch) selected="$argument"; break ;; esac
done
[[ -n "$selected" ]] || exit 99
if [[ "$selected" != watch ]]; then
  exec python3 "${DSR_WATCH_TEST_CASE%/*}/fixture/boundary.py" "$selected" "$@"
fi
python3 "${DSR_WATCH_TEST_CASE%/*}/fixture/boundary.py" watch "$@" || exit
source "$DSR_WATCH_TEST_ROOT/dsr" "$@"
''')
driver.chmod(0o755)
for executable, command in (("notify-send", "notification"), ("osascript", "notification-apple"), ("curl", "webhook")):
    (fixture / executable).write_text(
        '#!/usr/bin/env bash\nexec python3 "${DSR_WATCH_TEST_CASE%/*}/fixture/boundary.py" '
        + command + ' "$@"\n')
    (fixture / executable).chmod(0o755)
(fixture / "gh").write_text(r'''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
from pathlib import Path
args = sys.argv[1:]
case = Path(os.environ["DSR_WATCH_TEST_CASE"])
if args and args[0] == "auth":
    if len(args) > 1 and args[1] == "token": print("dsr-daemon-offline-fixture")
    raise SystemExit(0)
if args and args[0] == "api":
    endpoint = next((arg for arg in args[1:] if arg.startswith("repos/")), "")
    fd = os.open(case / "gh.jsonl", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.write(fd, (json.dumps(args) + "\n").encode()); os.close(fd)
    if endpoint == "repos/example/ntm/actions/runs/12345":
        if os.environ.get("DSR_WATCH_TEST_BLOCK") == "recovery":
            heartbeat = case / "recovery.heartbeat"
            child = subprocess.Popen([sys.executable, "-c", "import pathlib,sys,time\np=pathlib.Path(sys.argv[1]); end=time.monotonic()+30\nwhile time.monotonic()<end and not (p.parent/'recovery.release').exists():\n p.write_text(str(time.time_ns())); time.sleep(0.04)", str(heartbeat)])
            (case / "recovery.descendant").write_text(str(child.pid))
            deadline = time.monotonic() + 30
            while not (case / "recovery.release").exists():
                if time.monotonic() > deadline: raise SystemExit(98)
                time.sleep(0.04)
            child.wait(timeout=3)
        if (case / "recovery.status").exists():
            status = int((case / "recovery.status").read_text())
            if status == 143:
                os.kill(os.getpid(), signal.SIGTERM)
            raise SystemExit(status)
    if endpoint.split("?")[0].endswith("/jobs"): result = {"total_count": 0, "jobs": []}
    elif endpoint == "repos/example/ntm/actions/runs/12345": result = json.loads((case / "upstream.json").read_text())
    else:
        print("Unexpected fixture API: " + endpoint, file=sys.stderr); raise SystemExit(99)
    if "--include" in args: sys.stdout.write("HTTP/2 200 OK\r\n\r\n")
    print(json.dumps(result)); raise SystemExit(0)
raise SystemExit(99)
''')
(fixture / "gh").chmod(0o755)


def launch(case, args, extra=None):
    return subprocess.Popen([str(driver), "--json", "watch", *args], env=environment(case, **(extra or {})),
        cwd=case, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)


def collect(case, process, timeout=12):
    global sequence
    sequence += 1
    started, expired = time.monotonic(), False
    try: out, err = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        expired = True
        # This is the Popen-owned initial invocation, never a disk PID.
        os.killpg(process.pid, signal.SIGKILL)
        out, err = process.communicate(timeout=3)
    prefix = case / f"{sequence:03d}"
    prefix.with_suffix(".out").write_bytes(out); prefix.with_suffix(".err").write_bytes(err)
    try: document = json.loads(out)
    except ValueError: document = None
    return {"rc": process.returncode, "expired": expired, "elapsed": time.monotonic() - started,
            "out": out, "err": err, "invocation_pid": process.pid, "document": document}


def call(case, *args, extra=None, timeout=12): return collect(case, launch(case, args, extra), timeout)


def envelope(label, result, code):
    document = result["document"] or {}
    check(label + " returns the expected bounded status", not result["expired"] and result["rc"] == code)
    check(label + " emits one truthful watch JSON envelope", document.get("command") == "watch"
          and document.get("exit_code") == result["rc"]
          and document.get("status") == ("success" if code == 0 else "error"))
    return document.get("details", {})


def stop(case):
    result = call(case, "--stop")
    if result["rc"] == 0 and case in live: live.remove(case)
    return result


owned_records = {}
try:
    empty = new_case("empty")
    before = inventory(state_dir(empty))
    details = envelope("absent daemon status", call(empty, "--status"), 0)
    check("absent status is read-only and bypasses doctor", details.get("state") == "stopped"
          and details.get("running") is False and not records(empty, "doctor")
          and inventory(state_dir(empty)) == before)
    envelope("absent daemon stop", call(empty, "--stop"), 0)
    for options in (("--daemon", "--once"), ("--daemon", "--dry-run"), ("--status", "--interval", "10"),
                    ("--stop", "--auto-fallback"), ("--daemon", "--status")):
        result = call(empty, *options)
        check("incompatible daemon options refuse: " + " ".join(options), result["rc"] == 4
              and not result["expired"] and not records(empty, "doctor") and not daemon_dir(empty).exists())

    active = new_case("lifecycle")
    forwarded = ["--interval", "10", "--tool", "ntm", "--tool", "rch", "--confirm-polls", "2",
                 "--jobs", "3", "--max-attempts", "4", "--retry-delay", "7", "--max-concurrent", "1",
                 "--prerelease", "--draft", "--update-formulas", "--verify-upgrade",
                 "--verify-upgrade-all-hosts", "--verify-upgrade-platform", "linux/amd64", "--notify", "none"]
    start = call(active, "--daemon", *forwarded)
    details = envelope("daemon launch", start, 0)
    if start["rc"] != 0:
        raise RuntimeError("daemon launch failed: " + start["err"].decode(errors="replace"))
    live.append(active)
    check("launch closes captured stdout/stderr while monitoring remains live",
          details.get("mode") == "daemon" and details.get("state") == "running" and details.get("running") is True
          and start["elapsed"] < 8)
    check("daemon completes preflight and starts the real monitor poll", wait_for(lambda: records(active, "check"))
          and len(records(active, "doctor")) == 1)
    record_path = daemon_dir(active) / "instance.json"
    record = read_json(record_path, {})
    owned_records[active] = record_path.read_bytes()
    check("daemon ownership directory and record have private modes",
          stat.S_IMODE(daemon_dir(active).stat().st_mode) == 0o700 and stat.S_IMODE(record_path.stat().st_mode) == 0o600)
    check("running daemon holds the foreground watch mutex", not unlocked(state_dir(active) / "watch.lock"))
    check("running daemon exposes private typed control and reply FIFOs", all(
        stat.S_ISFIFO((daemon_dir(active) / name).stat().st_mode)
        and stat.S_IMODE((daemon_dir(active) / name).stat().st_mode) == 0o600
        for name in ("control.fifo", "reply.fifo")))
    supervisor = details.get("supervisor_pid")
    check("supervisor detaches from the launching session", isinstance(supervisor, int)
          and os.getsid(supervisor) != start["invocation_pid"])
    child_calls = [entry for entry in records(active, "watch") if "--daemon" not in entry["args"]
                   and "--status" not in entry["args"] and "--stop" not in entry["args"]]
    check("detached child receives all requested monitoring flags", bool(child_calls)
          and all(option in child_calls[-1]["args"] for option in forwarded))
    check("detached watcher stdin is disconnected", bool(child_calls) and stat.S_ISCHR(child_calls[-1]["stdin_mode"]))
    check("tool filters reach the actual check endpoint", all(value in records(active, "check")[0]["args"]
          for value in ("--tool", "ntm", "rch")))
    log = daemon_dir(active) / "watch.log"
    check("daemon logs its completed first poll durably", wait_for(lambda: log.exists() and b"Next check in" in log.read_bytes()))
    before, doctors = inventory(state_dir(active), fifo_traffic=True), len(records(active, "doctor"))
    status = envelope("live daemon status", call(active, "--status"), 0)
    check("status authenticates the same instance without state writes or preflight", status.get("running") is True
          and status.get("instance_id") == details.get("instance_id")
          and len(records(active, "doctor")) == doctors
          and inventory(state_dir(active), fifo_traffic=True) == before)
    concurrent = [launch(active, ("--status",)) for _ in range(2)]
    responses = [envelope("concurrent status " + str(index), collect(active, process), 0)
                 for index, process in enumerate(concurrent)]
    check("serialized clients receive their own authenticated responses", all(
        response.get("instance_id") == details.get("instance_id") and response.get("running") is True
        for response in responses))
    envelope("duplicate daemon launch", call(active, "--daemon", "--interval", "10"), 2)
    foreground = call(active, "--once")
    check("ordinary foreground watch respects the daemon mutex", foreground["rc"] == 2 and not foreground["expired"])

    victim = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"], start_new_session=True)
    victims.append(victim)
    forged = dict(record, instance_id=secrets.token_hex(32), pid=victim.pid)
    record_path.write_text(json.dumps(forged) + "\n")
    check("live foreign ownership cannot authorize status", call(active, "--status")["rc"] == 4)
    check("live foreign ownership never signals its recorded PID", call(active, "--stop")["rc"] == 4
          and victim.poll() is None and not unlocked(state_dir(active) / "watch.lock"))
    record_path.write_text("{broken\n")
    check("malformed ownership cannot stop the watcher", call(active, "--stop")["rc"] == 4
          and not unlocked(state_dir(active) / "watch.lock"))
    record_path.write_bytes(owned_records[active])
    channel = os.open(daemon_dir(active) / "control.fifo", os.O_WRONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try: os.write(channel, b"{broken\n")
    finally: os.close(channel)
    check("malformed control traffic leaves authenticated ownership usable", call(active, "--status")["rc"] == 0)
    stopped = envelope("owned daemon stop", stop(active), 0)
    check("stop confirms shutdown and promptly releases the monitor mutex", stopped.get("running") is False
          and wait_for(lambda: unlocked(state_dir(active) / "watch.lock"), timeout=2))
    check("stop removes owned IPC channels and retains diagnostics", all(
        not (daemon_dir(active) / name).exists() for name in ("control.fifo", "reply.fifo")) and log.is_file())
    envelope("stopped daemon status", call(active, "--status"), 0)

    preflight = new_case("preflight-failed")
    result = call(preflight, "--daemon", "--interval", "10", extra={"DSR_WATCH_TEST_DOCTOR_STATUS": "1"})
    envelope("failed doctor startup", result, 3)
    check("failed startup never polls or retains the watch mutex", not records(preflight, "check")
          and unlocked(state_dir(preflight) / "watch.lock"))
    retry = call(preflight, "--daemon", "--interval", "10")
    envelope("retry after failed startup", retry, 0)
    if retry["rc"] == 0:
        live.append(preflight)
        envelope("stop retried daemon", stop(preflight), 0)

    history = new_case("bad-history")
    (state_dir(history) / "triggered.json").write_text("{broken\n")
    envelope("malformed history startup", call(history, "--daemon", "--interval", "10"), 4)
    check("history refusal precedes the first poll and preserves its bytes", not records(history, "check")
          and unlocked(state_dir(history) / "watch.lock")
          and (state_dir(history) / "triggered.json").read_text() == "{broken\n")

    held = new_case("held-lock")
    with (state_dir(held) / "watch.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        envelope("foreground mutex prevents daemon startup", call(held, "--daemon", "--interval", "10"), 2)
        check("conflicting startup stops before polling", not records(held, "check"))

    stale = new_case("stale-owner")
    daemon_dir(stale).mkdir(mode=0o700)
    identity = daemon_dir(stale).stat()
    forged = dict(record, instance_id=secrets.token_hex(32), pid=victim.pid, supervisor_pid=victim.pid,
                  state_dir=str(state_dir(stale)), log_file=str(daemon_dir(stale) / "watch.log"),
                  directory_identity=[identity.st_dev, identity.st_ino])
    path = daemon_dir(stale) / "instance.json"
    path.write_text(json.dumps(forged) + "\n"); path.chmod(0o600)
    before = path.read_bytes()
    check("stale status refuses unverifiable ownership", call(stale, "--status")["rc"] == 4)
    check("stale stop preserves foreign process and evidence", call(stale, "--stop")["rc"] == 4
          and victim.poll() is None and path.read_bytes() == before)

    unsafe = new_case("linked-owner")
    external = unsafe / "unrelated"
    external.mkdir()
    (external / "sentinel").write_text("preserve\n")
    daemon_dir(unsafe).symlink_to(external, target_is_directory=True)
    before = inventory(external)
    check("linked ownership directory is never followed", call(unsafe, "--daemon", "--interval", "10")["rc"] == 4
          and call(unsafe, "--stop")["rc"] == 4 and inventory(external) == before and not records(unsafe, "doctor"))

    for probe in ("doctor", "check"):
        blocked = new_case("blocked-" + probe)
        startup = launch(blocked, ("--daemon", "--interval", "10"),
                         {"DSR_WATCH_TEST_BLOCK": probe, "GH_API_TIMEOUT": "10"})
        if probe == "check":
            envelope("launch before blocked poll completes", collect(blocked, startup), 0)
        reached = wait_for(lambda: (blocked / (probe + ".heartbeat")).exists()
                           and (daemon_dir(blocked) / "control.fifo").exists())
        check("blocked " + probe + " reaches its real descendant", reached)
        if reached:
            live.append(blocked)
            descendant = int((blocked / (probe + ".descendant")).read_text())
            check("probe descendant is live before stop", alive(descendant))
            if probe == "doctor":
                starting = envelope("status during preflight", call(blocked, "--status"), 0)
                check("startup remains unready during preflight", starting.get("state") == "starting")
            envelope("stop blocked " + probe, stop(blocked), 0)
            check("stop drains blocked " + probe + " and its descendant",
                  wait_for(lambda: not alive(descendant), timeout=2))
            heartbeat = (blocked / (probe + ".heartbeat")).read_bytes()
            time.sleep(0.2)
            check("stopped " + probe + " cannot continue writing", (blocked / (probe + ".heartbeat")).read_bytes() == heartbeat
                  and unlocked(state_dir(blocked) / "watch.lock"))
        if probe == "doctor":
            envelope("stopped preflight cannot report successful startup", collect(blocked, startup), 5)
            check("stopped preflight never reaches the first poll", not records(blocked, "check"))

    for ending in ("stop", "supervisor-loss"):
        worker = new_case("worker-" + ending, throttled=True)
        result = call(worker, "--daemon", "--interval", "10", "--tool", "ntm", "--auto-fallback", "--jobs", "3",
                      "--max-concurrent", "1", "--prerelease", "--draft", "--notify", "none")
        envelope(ending + " daemon with automatic fallback", result, 0)
        if result["rc"] == 0: live.append(worker)
        launched = wait_for(lambda: (worker / "fallback.started").exists(), timeout=7)
        check(ending + " watcher launches the actual fallback endpoint", launched)
        if not launched: continue
        invocation = read_json(worker / "fallback.started", {})
        check(ending + " forwards fallback concurrency and publication flags", all(value in invocation.get("args", [])
              for value in ("--jobs", "3", "--prerelease", "--draft", "--isolate-source")))
        if ending == "stop":
            envelope("stop while fallback remains active", stop(worker), 0)
        else:
            authority = envelope("authenticate supervisor before crash injection", call(worker, "--status"), 0)
            supervisor, watcher = authority["supervisor_pid"], authority["pid"]
            # Fault a live, IPC-authenticated process from this test's own
            # launch. Hold a pidfd where supported; never signal disk metadata.
            if hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"):
                descriptor = os.pidfd_open(supervisor)
                try: signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                finally: os.close(descriptor)
            else:
                os.kill(supervisor, signal.SIGKILL)
            gone = wait_for(lambda: not alive(watcher) and unlocked(state_dir(worker) / "watch.lock"), timeout=4)
            check("supervisor loss stops the actual watcher and releases its mutex", gone)
            if gone and worker in live: live.remove(worker)
            check("status refuses the crashed supervisor's stale ownership", call(worker, "--status")["rc"] == 4)
            check("stale stop cannot target surviving worker processes", call(worker, "--stop")["rc"] == 4
                  and alive(invocation.get("pid")))
        leases = list((state_dir(worker) / "watch-attempts").glob("*/active.lock"))
        check(ending + " preserves the actual fallback process and attempt lease",
              alive(invocation.get("pid")) and not (worker / "fallback.signalled").exists()
              and not (worker / "fallback.finished").exists() and len(leases) == 1 and not unlocked(leases[0])
              and unlocked(state_dir(worker) / "watch.lock"))
        (worker / "fallback.release").write_text("complete\n")
        check(ending + " fallback finishes normally after watcher shutdown",
              wait_for(lambda: (worker / "fallback.finished").exists()) and not (worker / "fallback.signalled").exists())
        check(ending + " attempt releases its own lease", wait_for(lambda: all(unlocked(path) for path in leases)))
        (worker / "check.json").write_text('{"details":{"throttled":[]}}\n')
        result = call(worker, "--once")
        check(ending + " leaves foreground once able to reconcile the completion", result["rc"] == 0
              and read_json(state_dir(worker) / "triggered.json", {}).get("attempts", {}).get("12345", {}).get("status") == "succeeded")
        check(ending + " cannot replay the completed fallback", len(records(worker, "fallback")) == 1)

    for ending in ("stop", "supervisor-loss"):
        recovery = new_case("recovery-" + ending)
        retained = retain_pending(recovery)
        result = call(recovery, "--daemon", "--interval", "10", "--tool", "ntm", "--auto-fallback",
                      extra={"DSR_WATCH_TEST_BLOCK": "recovery", "GH_API_TIMEOUT": "20"})
        envelope(ending + " daemon with retained recovery", result, 0)
        if result["rc"] == 0: live.append(recovery)
        reached = wait_for(lambda: (recovery / "recovery.heartbeat").exists(), timeout=7)
        check(ending + " reaches the real retained-run API descendant", reached)
        if not reached: continue
        descendant = int((recovery / "recovery.descendant").read_text())
        if ending == "stop":
            envelope("stop blocked retained-run recovery", stop(recovery), 0)
        else:
            authority = envelope("authenticate supervisor during recovery", call(recovery, "--status"), 0)
            supervisor, watcher = authority["supervisor_pid"], authority["pid"]
            if hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"):
                descriptor = os.pidfd_open(supervisor)
                try: signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                finally: os.close(descriptor)
            else:
                os.kill(supervisor, signal.SIGKILL)
            gone = wait_for(lambda: not alive(watcher), timeout=4)
            check("supervisor loss stops watcher during retained recovery", gone)
            if gone and recovery in live: live.remove(recovery)
        check(ending + " drains retained-run API descendants",
              wait_for(lambda: not alive(descendant), timeout=3))
        heartbeat = (recovery / "recovery.heartbeat").read_bytes()
        time.sleep(0.2)
        check(ending + " prevents further recovery writes and releases the watch mutex",
              (recovery / "recovery.heartbeat").read_bytes() == heartbeat
              and unlocked(state_dir(recovery) / "watch.lock"))
        check(ending + " retains pending identity without a new attempt or fallback",
              (state_dir(recovery) / "triggered.json").read_bytes() == retained
              and not records(recovery, "fallback")
              and not (state_dir(recovery) / "watch-attempts").exists())
        (recovery / "recovery.release").write_text("complete\n")

    for status in (8, 143):
        recovery = new_case("recovery-status-" + str(status))
        retained = retain_pending(recovery)
        (recovery / "recovery.status").write_text(str(status))
        result = call(recovery, "--daemon", "--interval", "10", "--auto-fallback")
        envelope("recovery API status " + str(status) + " startup", result, 0)
        if result["rc"] == 0: live.append(recovery)
        if status == 143:
            check("interrupted recovery stops the daemon with the public interrupted status", wait_for(
                lambda: read_json(daemon_dir(recovery) / "instance.json", {}).get("last_exit_code") == 5))
            if recovery in live: live.remove(recovery)
        else:
            log = daemon_dir(recovery) / "watch.log"
            check("unavailable recovery retains monitoring for a later check",
                  wait_for(lambda: log.exists() and b"Next check in" in log.read_bytes()))
            envelope("stop after ordinary recovery API failure", stop(recovery), 0)
        check("API status " + str(status) + " retains pending work without starting fallback",
              (state_dir(recovery) / "triggered.json").read_bytes() == retained
              and not records(recovery, "fallback") and unlocked(state_dir(recovery) / "watch.lock"))

    recovery = new_case("recovery-success")
    retain_pending(recovery)
    observed = read_json(recovery / "upstream.json")
    observed.update(status="completed", conclusion="failure")
    (recovery / "upstream.json").write_text(json.dumps(observed) + "\n")
    (recovery / "fallback.release").write_text("complete\n")
    result = call(recovery, "--daemon", "--interval", "10", "--tool", "ntm", "--auto-fallback")
    envelope("verified upstream failure recovery startup", result, 0)
    if result["rc"] == 0: live.append(recovery)
    check("owned recovery probe still authorizes a valid retained fallback",
          wait_for(lambda: (recovery / "fallback.finished").exists(), timeout=7)
          and len(records(recovery, "fallback")) == 1)
    envelope("stop after successful retained recovery", stop(recovery), 0)
    check("recovered fallback keeps the original source and terminal-failure admission",
          read_json(state_dir(recovery) / "triggered.json", {}).get("attempts", {}).get("12345", {}).get(
              "watch_admission", {}).get("reason") == "upstream_failure")

    # A daemon must own notification delivery until release-worker admission.
    # Desktop and HTTP endpoints above are local fixtures; no message leaves
    # this test, while real delivery guards, descendants and locks execute.
    for ending in ("stop", "supervisor-loss"):
        notification = new_case("notification-throttled-" + ending, throttled=True)
        retained = retain_pending(notification)
        result = call(notification, "--daemon", "--interval", "10", "--auto-fallback", "--notify", "desktop",
                      extra={"DSR_WATCH_TEST_NOTIFICATION": "throttled", "DSR_NOTIFY_TIMEOUT": "30"})
        envelope(ending + " daemon with blocked throttle notification", result, 0)
        if result["rc"] == 0: live.append(notification)
        reached = wait_for(lambda: (notification / "notification.heartbeat").exists(), timeout=7)
        check(ending + " reaches a real notification descendant before release admission", reached)
        if not reached: continue
        descendant = int((notification / "notification.descendant").read_text())
        if ending == "stop":
            stopped = stop(notification)
            details = envelope("stop blocked throttle notification", stopped, 0)
            check("notification stop does not wait for delivery timeout or forced watcher death",
                  stopped["elapsed"] < 3 and details.get("forced") is False)
        else:
            authority = envelope("authenticate supervisor during notification", call(notification, "--status"), 0)
            supervisor, watcher = authority["supervisor_pid"], authority["pid"]
            if hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"):
                descriptor = os.pidfd_open(supervisor)
                try: signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                finally: os.close(descriptor)
            else:
                os.kill(supervisor, signal.SIGKILL)
            gone = wait_for(lambda: not alive(watcher), timeout=4)
            check("supervisor loss stops the watcher during notification delivery", gone)
            if gone and notification in live: live.remove(notification)
        check(ending + " drains notification descendants",
              wait_for(lambda: not alive(descendant), timeout=3))
        heartbeat = (notification / "notification.heartbeat").read_bytes()
        time.sleep(0.2)
        check(ending + " freezes notification writes and releases the watcher mutex",
              (notification / "notification.heartbeat").read_bytes() == heartbeat
              and unlocked(state_dir(notification) / "watch.lock"))
        check(ending + " cannot spend a pending attempt or start fallback during notification cancellation",
              (state_dir(notification) / "triggered.json").read_bytes() == retained
              and not records(notification, "fallback")
              and not (state_dir(notification) / "watch-attempts").exists())
        (notification / "notification.release").write_text("complete\n")

    for ending in ("stop", "supervisor-loss"):
        worker = new_case("notification-worker-" + ending, throttled=True)
        result = call(worker, "--daemon", "--interval", "10", "--auto-fallback", "--notify", "desktop",
                      extra={"DSR_WATCH_TEST_NOTIFICATION": "started", "DSR_NOTIFY_TIMEOUT": "30"})
        envelope(ending + " daemon with blocked started notification", result, 0)
        if result["rc"] == 0: live.append(worker)
        reached = wait_for(lambda: (worker / "notification.heartbeat").exists(), timeout=7)
        check(ending + " reaches the worker's real notification descendant", reached)
        if not reached: continue
        descendant = int((worker / "notification.descendant").read_text())
        launched = wait_for(lambda: (worker / "fallback.started").exists(), timeout=3)
        check("a slow started notification does not delay the actual fallback child", launched)
        invocation = read_json(worker / "fallback.started", {})
        if ending == "stop":
            stopped = stop(worker)
            details = envelope("stop while worker notification waits", stopped, 0)
            check("worker notification does not delay daemon stop or require forced death",
                  stopped["elapsed"] < 3 and details.get("forced") is False)
        else:
            authority = envelope("authenticate supervisor while worker notifies", call(worker, "--status"), 0)
            supervisor, watcher = authority["supervisor_pid"], authority["pid"]
            if hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"):
                descriptor = os.pidfd_open(supervisor)
                try: signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                finally: os.close(descriptor)
            else:
                os.kill(supervisor, signal.SIGKILL)
            gone = wait_for(lambda: not alive(watcher) and unlocked(state_dir(worker) / "watch.lock"), timeout=4)
            check("supervisor loss stops monitoring while the admitted worker notifies", gone)
            if gone and worker in live: live.remove(worker)
        leases = list((state_dir(worker) / "watch-attempts").glob("*/active.lock"))
        check(ending + " preserves the already launched fallback and its notification",
              launched and alive(invocation.get("pid")) and alive(descendant)
              and len(leases) == 1 and not unlocked(leases[0])
              and unlocked(state_dir(worker) / "watch.lock")
              and not (worker / "fallback.signalled").exists())

        # Simulate losing only the watcher's post-fork promotion. A starting
        # record is still owned by the real live worker, not free capacity.
        journal_path = state_dir(worker) / "triggered.json"
        journal = read_json(journal_path, {})
        attempt = journal.get("attempts", {}).get("12345")
        if attempt is not None:
            attempt["status"] = "starting"
            journal_path.write_text(json.dumps(journal) + "\n")
            once = call(worker, "--once", "--auto-fallback", "--max-concurrent", "1")
            check("a surviving starting worker still occupies its admission slot",
                  once["rc"] == 0 and (once["document"] or {}).get("details", {}).get("active_attempts") == 1
                  and len(records(worker, "fallback")) == 1
                  and read_json(journal_path, {}).get("attempts", {}).get("12345", {}).get("status") == "starting")

        (worker / "notification.release").write_text("complete\n")
        (worker / "fallback.release").write_text("complete\n")
        check(ending + " admitted fallback finishes normally after notification release",
              wait_for(lambda: (worker / "fallback.finished").exists(), timeout=7)
              and not (worker / "fallback.signalled").exists())
        check(ending + " completed worker drains its notification and releases its lease",
              wait_for(lambda: not alive(descendant) and all(unlocked(path) for path in leases), timeout=5))
        (worker / "check.json").write_text('{"details":{"throttled":[]}}\n')
        once = call(worker, "--once")
        check("the retained starting record reconciles only from its real successful completion",
              once["rc"] == 0 and read_json(journal_path, {}).get("attempts", {}).get("12345", {}).get("status") == "succeeded"
              and len(records(worker, "fallback")) == 1)

    orphan = new_case("starting-without-worker", throttled=True)
    retain_pending(orphan)
    orphan_record = dict(read_json(state_dir(orphan) / "triggered.json")["pending"]["12345"],
                         attempt=1, status="starting", started_epoch=1, next_retry_at=None,
                         attempt_id="12345.NoChild1", resume_run_id="")
    orphan_directory = state_dir(orphan) / "watch-attempts" / orphan_record["attempt_id"]
    orphan_directory.mkdir(parents=True)
    (orphan_directory / "active.lock").touch()
    (state_dir(orphan) / "triggered.json").write_text(json.dumps({"schema_version": 2,
        "runs": {"12345": "2000-01-01T00:00:00Z"}, "attempts": {"12345": orphan_record},
        "pending": {}, "last_check": None}) + "\n")
    once = call(orphan, "--once", "--auto-fallback", "--retry-delay", "1")
    orphan_saved = read_json(state_dir(orphan) / "triggered.json", {}).get("attempts", {}).get("12345", {})
    check("a starting record without a worker or completion is blocked instead of retried",
          once["rc"] == 0 and orphan_saved.get("status") == "blocked"
          and orphan_saved.get("next_retry_at") is None and not records(orphan, "fallback"))

    configured = new_case("configured-notifications", throttled=True)
    sensitive_name = "ghp_" + "A" * 36
    configured_repo = "example/" + sensitive_name
    configured_run = read_json(configured / "check.json")
    configured_run["details"]["throttled"][0]["repo"] = configured_repo
    (configured / "check.json").write_text(json.dumps(configured_run) + "\n")
    (configured / "config/repos.d/ntm.yaml").write_text(
        "tool_name: ntm\nrepo: " + configured_repo + "\nworkflow: .github/workflows/release.yml\n")
    selected_config = configured / "notification-config.yaml"
    webhooks = ("https://hooks.slack.com/services/fixture/controlled/delivery",
                "https://discord.com/api/webhooks/12345/controlled_delivery")
    selected_config.write_text("threshold_seconds: 600\nnotifications:\n  slack_webhook: "
                              + webhooks[0] + "\n  discord_webhook: " + webhooks[1] + "\n")
    result = call(configured, "--daemon", "--interval", "10", "--tool", "ntm", "--notify", "slack,discord",
                  extra={"DSR_CONFIG_FILE": str(selected_config), "DSR_SLACK_WEBHOOK": "", "DSR_DISCORD_WEBHOOK": ""})
    envelope("configured daemon notifications startup", result, 0)
    if result["rc"] == 0: live.append(configured)
    delivered = wait_for(lambda: len(records(configured, "webhook")) == 2, timeout=7)
    check("managed notification child resolves both webhooks from the selected configuration", delivered
          and {entry["args"][-1] for entry in records(configured, "webhook")} == set(webhooks))
    payloads = [entry["args"][entry["args"].index("--data") + 1] for entry in records(configured, "webhook")]
    check("managed notification child preserves secret redaction before local delivery",
          len(payloads) == 2 and all(sensitive_name not in payload and "***" in payload for payload in payloads))
    envelope("stop after configured local notification delivery", stop(configured), 0)

    failed_delivery = new_case("notification-failure", throttled=True)
    (failed_delivery / "fallback.release").write_text("complete\n")
    result = call(failed_delivery, "--daemon", "--interval", "10", "--auto-fallback", "--notify", "desktop",
                  extra={"DSR_WATCH_TEST_NOTIFICATION_STATUS": "1"})
    envelope("ordinary notification failure startup", result, 0)
    if result["rc"] == 0: live.append(failed_delivery)
    check("ordinary delivery failure does not withdraw admitted fallback",
          wait_for(lambda: (failed_delivery / "fallback.finished").exists(), timeout=7)
          and len(records(failed_delivery, "fallback")) == 1)
    envelope("stop after ordinary notification failure", stop(failed_delivery), 0)
    check("failed delivery remains eligible for notification retry",
          not (state_dir(failed_delivery) / "notifications/sent.jsonl").exists())

    refused_log = new_case("launch-log-refusal", throttled=True)
    log_target = refused_log / "unrelated.log"
    log_target.write_text("preserve\n")
    (state_dir(refused_log) / "fallback-12345.log").symlink_to(log_target)
    result = call(refused_log, "--daemon", "--interval", "10", "--auto-fallback")
    envelope("launcher local refusal startup", result, 0)
    if result["rc"] == 0: live.append(refused_log)
    def refused_lease_released():
        leases = list((state_dir(refused_log) / "watch-attempts").glob("*/active.lock"))
        return len(leases) == 1 and unlocked(leases[0])
    check("direct-shell launcher releases its private attempt descriptor on preparation failure",
          wait_for(refused_lease_released, timeout=7)
          and not records(refused_log, "fallback") and log_target.read_text() == "preserve\n"
          and not read_json(state_dir(refused_log) / "triggered.json", {}).get("attempts"))
    envelope("stop after local launch refusal", stop(refused_log), 0)

    for name in ("instance.json", "watch.log"):
        fifo = new_case("fifo-" + name.replace(".", "-"))
        daemon_dir(fifo).mkdir(mode=0o700)
        os.mkfifo(daemon_dir(fifo) / name, 0o600)
        if name == "instance.json":
            result = call(fifo, "--status", timeout=3)
            check("FIFO ownership refuses status without a blocking open", result["rc"] == 4 and not result["expired"])
            result = call(fifo, "--stop", timeout=3)
            check("FIFO ownership refuses stop without a blocking open", result["rc"] == 4 and not result["expired"])
        else:
            result = call(fifo, "--daemon", "--interval", "10", timeout=4)
            check("FIFO log refuses startup without a blocking open", result["rc"] == 4 and not result["expired"]
                  and not records(fifo, "doctor"))
finally:
    for case in cases:
        for marker in ("fallback.release", "doctor.release", "check.release", "recovery.release", "notification.release"):
            (case / marker).write_text("cleanup\n")
    for case in list(live):
        if case in owned_records:
            (daemon_dir(case) / "instance.json").write_bytes(owned_records[case])
        try: stop(case)
        except (OSError, subprocess.SubprocessError): pass
        (case / "halt").write_text("stop at next check\n")
    for victim in victims:
        if victim.poll() is None:
            victim.terminate(); victim.wait(timeout=3)

print(f"Watch daemon integration: {passed} passed, {failed} failed; evidence {work}", flush=True)
raise SystemExit(1 if failed else 0)
PY
