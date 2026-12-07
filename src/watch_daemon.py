#!/usr/bin/env python3
"""Owned local lifecycle for dsr watch; loaded only by daemon commands."""

import argparse
import datetime
import errno
import json
import os
import pathlib
import select
import selectors
import signal
import socket
import stat
import subprocess
import sys
import time
import uuid

try:
    import fcntl
except ImportError:
    fcntl = None


class Refusal(Exception):
    def __init__(self, code, message, details=None):
        super().__init__(message)
        self.code = code
        self.details = details or {}


def stamp():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def identity(info):
    return [info.st_dev, info.st_ino]


def code_of(code):
    return 128 - code if code < 0 else code


class Directory:
    def __init__(self, state, create=False):
        self.state = str(pathlib.Path(state).absolute().resolve())
        self.path = os.path.join(self.state, "watch-daemon")
        if create:
            os.makedirs(self.state, exist_ok=True)
            try:
                os.mkdir(self.path, 0o700)
            except FileExistsError:
                pass
        try:
            self.fd = os.open(self.path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        except FileNotFoundError:
            raise Refusal(0, "No managed watcher", {"state": "stopped", "running": False})
        except OSError as exc:
            raise Refusal(4, "Cannot open private watcher control directory: " + str(exc))
        info = os.fstat(self.fd)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) & 0o077:
            os.close(self.fd)
            raise Refusal(4, "Watcher control directory must be owned by this user and private")
        self.identity = identity(info)

    def intact(self):
        try:
            info = os.lstat(self.path)
        except OSError:
            raise Refusal(4, "Watcher control directory is unavailable")
        if not stat.S_ISDIR(info.st_mode) or identity(info) != self.identity:
            raise Refusal(4, "Watcher control directory was replaced")

    def info(self, name):
        try:
            return os.stat(name, dir_fd=self.fd, follow_symlinks=False)
        except FileNotFoundError:
            return None

    def regular(self, name, flags, create=False):
        self.intact()
        try:
            fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK | (os.O_CREAT if create else 0),
                         0o600, dir_fd=self.fd)
        except OSError as exc:
            raise Refusal(4, "Cannot open watcher " + name + ": " + str(exc))
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) & 0o077):
            os.close(fd)
            raise Refusal(4, "Watcher " + name + " must be a private owned regular file")
        return fd

    def lock(self, create=False):
        fd = self.regular("supervisor.lock", os.O_RDWR, create)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            return None
        return fd

    def fifo(self, name, flags, expected=None):
        self.intact()
        try:
            fd = os.open(name, flags | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=self.fd)
        except OSError as exc:
            raise Refusal(4, "Cannot open watcher pipe " + name + ": " + str(exc))
        info = os.fstat(fd)
        if (not stat.S_ISFIFO(info.st_mode) or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1
                or (expected is not None and identity(info) != expected)):
            os.close(fd)
            raise Refusal(4, "Watcher pipe identity does not match: " + name)
        return fd

    def record(self):
        if self.info("instance.json") is None:
            return None
        fd = self.regular("instance.json", os.O_RDONLY)
        with os.fdopen(fd) as stream:
            try:
                value = json.loads(stream.read(16385))
            except (ValueError, OSError):
                raise Refusal(4, "Invalid watcher ownership receipt")
        if not isinstance(value, dict):
            raise Refusal(4, "Invalid watcher ownership receipt")
        token = value.get("instance_id")
        if (value.get("schema_version") != 1 or value.get("state_dir") != self.state
                or value.get("directory_identity") != self.identity
                or not isinstance(token, str) or len(token) != 64
                or any(c not in "0123456789abcdef" for c in token)
                or any(type(value.get(key)) is not int or value[key] <= 0
                       for key in ("pid", "supervisor_pid"))
                or value.get("state") not in ("starting", "running", "stopping", "stopped", "failed")
                or value.get("log_file") != os.path.join(self.path, "watch.log")
                or any(not isinstance(value.get(key), list) or len(value[key]) != 2
                       or any(type(number) is not int or number < 0 for number in value[key])
                       for key in ("control_identity", "reply_identity"))):
            raise Refusal(4, "Watcher ownership receipt does not identify this instance")
        return value

    def write(self, value):
        self.intact()
        if self.info("instance.json") is not None:
            os.close(self.regular("instance.json", os.O_RDONLY))
        name = ".instance-" + uuid.uuid4().hex
        fd = self.regular(name, os.O_WRONLY | os.O_EXCL, True)
        try:
            with os.fdopen(fd, "w") as stream:
                json.dump(value, stream, separators=(",", ":"))
                stream.write("\n")
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(name, "instance.json", src_dir_fd=self.fd, dst_dir_fd=self.fd)
            os.fsync(self.fd)
        finally:
            if self.info(name) is not None:
                os.unlink(name, dir_fd=self.fd)


def public(record):
    keys = ("instance_id", "pid", "supervisor_pid", "started_at", "state_dir",
            "log_file", "state", "process_start", "last_exit_code", "forced")
    result = {key: record[key] for key in keys if key in record}
    result["running"] = record["state"] in ("starting", "running", "stopping")
    return result


class PipeConnection:
    def __init__(self, fd, atomic=False):
        self.fd = fd
        self.atomic = atomic
        self.timeout = 2
        self.buffer = b""

    def fileno(self):
        return self.fd

    def settimeout(self, value):
        self.timeout = value

    def sendall(self, data):
        if self.atomic:
            if len(data) > os.fpathconf(self.fd, "PC_PIPE_BUF"):
                raise Refusal(4, "Watcher control request exceeds atomic pipe capacity")
            if os.write(self.fd, data) != len(data):
                raise Refusal(4, "Incomplete watcher control write")
            return
        # Only this supervisor writes replies. Framing and serialized clients
        # allow a response larger than POSIX's minimum 512-byte PIPE_BUF.
        deadline = time.monotonic() + self.timeout
        while data:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([], [self.fd], [], remaining)[1]:
                raise TimeoutError("Watcher control write deadline")
            try:
                count = os.write(self.fd, data)
            except BlockingIOError:
                continue
            if count <= 0:
                raise Refusal(4, "Incomplete watcher control write")
            data = data[count:]

    def recv(self, size):
        if not self.buffer:
            if not select.select([self.fd], [], [], self.timeout)[0]:
                raise TimeoutError("Watcher control response deadline")
            self.buffer = os.read(self.fd, size)
        if b"\n" in self.buffer:
            line, self.buffer = self.buffer.split(b"\n", 1)
            return line + b"\n"
        result, self.buffer = self.buffer, b""
        return result

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def send(connection, value):
    connection.sendall((json.dumps(value, separators=(",", ":")) + "\n").encode())


def receive(connection, timeout=2):
    deadline = time.monotonic() + timeout
    data = bytearray()
    while b"\n" not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Watcher control response deadline")
        connection.settimeout(remaining)
        part = connection.recv(4096)
        if not part or len(data) + len(part) > 16384:
            raise Refusal(4, "Incomplete or oversized watcher control response")
        data.extend(part)
    line, tail = bytes(data).split(b"\n", 1)
    if tail:
        raise Refusal(4, "Multiple watcher control messages")
    try:
        result = json.loads(line)
    except ValueError:
        raise Refusal(4, "Invalid watcher control response")
    if not isinstance(result, dict):
        raise Refusal(4, "Invalid watcher control response")
    return result


AUTHORITY = ("instance_id", "pid", "supervisor_pid", "state_dir", "directory_identity")


def control(state, action):
    directory = Directory(state)
    record = directory.record()
    if record is None:
        lock = directory.lock()
        if lock is None:
            raise Refusal(4, "Watcher custody exists without an ownership receipt")
        os.close(lock)
        return {"state": "stopped", "running": False}
    lock = directory.lock()
    if lock is not None:
        os.close(lock)
        if (record["state"] in ("stopped", "failed")
                and directory.info("control.fifo") is None and directory.info("reply.fifo") is None):
            result = public(record)
            result.update(state="stopped", running=False)
            return result
        raise Refusal(4, "Stale watcher receipt; no owned process was signalled",
                      {"state": "stale", "running": False})
    client_lock = directory.regular("client.lock", os.O_RDWR)
    deadline = time.monotonic() + (10 if action == "stop" else 2)
    while True:
        try:
            fcntl.flock(client_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                os.close(client_lock)
                raise Refusal(4, "Watcher control is busy")
            time.sleep(0.02)
    request = {key: record[key] for key in AUTHORITY}
    request["action"] = action
    request["request_id"] = uuid.uuid4().hex
    response_pipe = request_pipe = None
    try:
        response_pipe = PipeConnection(directory.fifo("reply.fifo", os.O_RDWR, record["reply_identity"]))
        # A client that disappeared can leave a response in this precreated
        # channel. Exclusive client custody and request IDs keep it inert.
        while select.select([response_pipe.fd], [], [], 0)[0]:
            os.read(response_pipe.fd, 4096)
        request_pipe = PipeConnection(directory.fifo("control.fifo", os.O_WRONLY, record["control_identity"]), atomic=True)
        send(request_pipe, request)
        deadline = time.monotonic() + (10 if action == "stop" else 2)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Watcher control response deadline")
            response = receive(response_pipe, remaining)
            if response.get("request_id") == request["request_id"]:
                break
    except (OSError, TimeoutError) as exc:
        raise Refusal(4, "Cannot confirm watcher ownership or completion: " + str(exc))
    finally:
        if request_pipe is not None:
            request_pipe.close()
        if response_pipe is not None:
            response_pipe.close()
        os.close(client_lock)
    if response.get("instance_id") != record["instance_id"]:
        raise Refusal(4, "Watcher control response changed ownership")
    if response.get("error"):
        raise Refusal(4, response["error"])
    result = response.get("details")
    if not isinstance(result, dict):
        raise Refusal(4, "Missing watcher control result")
    if action == "stop" and (result.get("state") != "stopped" or result.get("running") is not False):
        raise Refusal(4, "Watcher stop has not completed")
    return result


def process_start(pid):
    try:
        text = pathlib.Path("/proc/" + str(pid) + "/stat").read_text()
        return "proc:" + text.rsplit(") ", 1)[1].split()[19]
    except (OSError, IndexError):
        return "owned-child:" + stamp()


def start(args):
    directory = Directory(args.state_dir, True)
    lock = directory.lock(True)
    if lock is None:
        try:
            details = control(args.state_dir, "status")
        except Refusal:
            details = {"state": "unknown", "running": None}
        raise Refusal(2, "Another managed watcher owns this state directory", details)
    old = directory.record()
    for name, field in (("control.fifo", "control_identity"), ("reply.fifo", "reply_identity")):
        old_pipe = directory.info(name)
        if old_pipe is not None:
            if (old is None or not stat.S_ISFIFO(old_pipe.st_mode)
                    or identity(old_pipe) != old[field] or old_pipe.st_uid != os.getuid()):
                raise Refusal(4, "Refusing an unowned watcher control pipe")
            os.unlink(name, dir_fd=directory.fd)
    os.close(directory.regular("client.lock", os.O_RDWR, True))
    log_fd = directory.regular("watch.log", os.O_WRONLY | os.O_APPEND, True)
    parent, child = socket.socketpair()
    token = uuid.uuid4().hex + uuid.uuid4().hex
    command = list(args.command)
    if command and command[0] == "--":
        command.pop(0)
    if not command:
        raise Refusal(4, "Missing watcher entrypoint")
    command[0] = str(pathlib.Path(command[0]).absolute())
    if not os.path.isfile(command[0]) or not os.access(command[0], os.X_OK):
        raise Refusal(4, "Watcher entrypoint must be an executable file")
    server = subprocess.Popen(
        [sys.executable, __file__, "serve", "--state-dir", directory.state,
         "--lock-fd", str(lock), "--startup-fd", str(child.fileno()),
         "--instance", token, "--startup-timeout", str(args.startup_timeout), "--"] + command,
        stdin=subprocess.DEVNULL, stdout=log_fd, stderr=log_fd,
        close_fds=True, pass_fds=(lock, child.fileno()), start_new_session=True)
    child.close()
    os.close(lock)
    os.close(log_fd)
    try:
        response = receive(parent, args.startup_timeout)
        if response.get("ready") is True and response.get("instance_id") == token:
            send(parent, {"start": token})
            response = receive(parent, 5)
        if response.get("ok") is not True or response.get("instance_id") != token:
            code = response.get("exit_code", 4)
            if type(code) is not int or code not in (2, 3, 4, 5, 8):
                code = 4
            raise Refusal(code, response.get("error", "Watcher startup failed"), response.get("details"))
        return response["details"]
    except (OSError, TimeoutError) as exc:
        raise Refusal(4, "Watcher startup was not confirmed: " + str(exc))
    finally:
        # Before authorization, EOF makes the supervisor retire its child.
        # After authorization the detached service owns its own lifetime.
        parent.close()


def serve(args):
    directory = Directory(args.state_dir)
    startup = socket.socket(fileno=args.startup_fd)
    listener = None
    worker_end, child_end = socket.socketpair()
    lifetime_read, lifetime_write = os.pipe()
    cancel_read, cancel_write = os.pipe()
    worker = None
    record = None
    control_identity = reply_identity = None
    ready = authorized = stop_requested = forced = False
    stop_at = None
    startup_open = True
    startup_buffer = worker_buffer = control_buffer = b""
    stop_clients = []
    requested_signal = [False]
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda _signum, _frame: requested_signal.__setitem__(0, True))
    try:
        os.mkfifo("control.fifo", 0o600, dir_fd=directory.fd)
        control_identity = identity(directory.info("control.fifo"))
        listener = PipeConnection(directory.fifo("control.fifo", os.O_RDWR, control_identity))
        os.mkfifo("reply.fifo", 0o600, dir_fd=directory.fd)
        reply_identity = identity(directory.info("reply.fifo"))
        command = args.command[1:] if args.command and args.command[0] == "--" else args.command
        environment = dict(os.environ, DSR_WATCH_DAEMON_FD=str(child_end.fileno()),
                           DSR_WATCH_DAEMON_INSTANCE=args.instance,
                           DSR_WATCH_DAEMON_TIMEOUT=str(args.startup_timeout),
                           DSR_WATCH_DAEMON_LIFETIME_FD=str(lifetime_read),
                           DSR_WATCH_DAEMON_CANCEL_READ_FD=str(cancel_read),
                           DSR_WATCH_DAEMON_CANCEL_FD=str(cancel_write))
        worker = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                  stdout=sys.stdout, stderr=sys.stderr, env=environment,
                                  close_fds=True, pass_fds=(child_end.fileno(), lifetime_read, cancel_read, cancel_write))
        child_end.close()
        os.close(lifetime_read)
        lifetime_read = None
        os.close(cancel_read)
        os.close(cancel_write)
        cancel_read = cancel_write = None
        record = dict(schema_version=1, instance_id=args.instance, pid=worker.pid,
                      supervisor_pid=os.getpid(), process_start=process_start(worker.pid),
                      started_at=stamp(), state_dir=directory.state, state="starting",
                      directory_identity=directory.identity, control_identity=control_identity,
                      reply_identity=reply_identity,
                      log_file=os.path.join(directory.path, "watch.log"))
        largest_request = {key: record[key] for key in AUTHORITY}
        largest_request.update(action="status", request_id="0" * 32)
        if len((json.dumps(largest_request, separators=(",", ":")) + "\n").encode()) > os.fpathconf(listener.fd, "PC_PIPE_BUF"):
            raise Refusal(4, "Watcher ownership request exceeds atomic control capacity")
        directory.write(record)
        deadline = time.monotonic() + args.startup_timeout
        selected = selectors.DefaultSelector()
        selected.register(listener, selectors.EVENT_READ, "control")
        selected.register(startup, selectors.EVENT_READ, "startup")
        selected.register(worker_end, selectors.EVENT_READ, "worker")
        startup.setblocking(False)
        worker_end.setblocking(False)
        while True:
            directory.intact()
            current_pipe = directory.info("control.fifo")
            current_reply = directory.info("reply.fifo")
            if (current_pipe is None or identity(current_pipe) != control_identity
                    or current_reply is None or identity(current_reply) != reply_identity):
                requested_signal[0] = True
            if requested_signal[0] or (not authorized and time.monotonic() >= deadline):
                stop_requested = True
            if stop_requested and stop_at is None:
                os.close(lifetime_write)
                lifetime_write = None
                record["state"] = "stopping"
                directory.write(record)
                worker.terminate()
                stop_at = time.monotonic()
            if stop_at is not None and time.monotonic() - stop_at >= 5 and worker.poll() is None:
                forced = True
                worker.kill()
            status = worker.poll()
            if status is not None:
                status = code_of(status)
                record.update(state="stopped" if authorized or stop_requested else "failed",
                              last_exit_code=status, forced=forced)
                directory.write(record)
                if startup_open:
                    try:
                        send(startup, {"instance_id": args.instance, "exit_code": 5 if stop_requested else status,
                                       "error": "Watcher stopped during startup" if stop_requested else
                                       "Watcher exited before startup admission", "details": public(record)})
                    except OSError:
                        pass
                for connection, request_id in stop_clients:
                    try:
                        send(connection, {"instance_id": args.instance, "request_id": request_id,
                                          "details": public(record)})
                    except (OSError, Refusal):
                        pass
                    connection.close()
                return 0
            for key, _mask in selected.select(0.05):
                if key.data == "control":
                    control_buffer += os.read(listener.fd, 4096)
                    if len(control_buffer) > 16384:
                        control_buffer = b""
                    while b"\n" in control_buffer:
                        line, control_buffer = control_buffer.split(b"\n", 1)
                        connection = None
                        try:
                            request = json.loads(line)
                            request_id = request.get("request_id")
                            if (not isinstance(request_id, str) or len(request_id) != 32
                                    or any(c not in "0123456789abcdef" for c in request_id)):
                                continue
                            connection = PipeConnection(directory.fifo("reply.fifo", os.O_WRONLY, reply_identity))
                            response = {"instance_id": args.instance, "request_id": request_id}
                            if any(request.get(field) != record[field] for field in AUTHORITY):
                                response["error"] = "Watcher ownership does not match"
                            elif request.get("action") == "status":
                                response["details"] = public(record)
                            elif request.get("action") == "stop":
                                stop_requested = True
                                stop_clients.append((connection, request_id))
                                connection = None
                            else:
                                response["error"] = "Invalid watcher control action"
                            if connection is not None:
                                send(connection, response)
                        except (OSError, Refusal, ValueError, AttributeError):
                            pass
                        finally:
                            if connection is not None:
                                connection.close()
                elif key.data == "startup":
                    part = startup.recv(4096)
                    if not part:
                        selected.unregister(startup)
                        startup_open = False
                        if not authorized:
                            stop_requested = True
                    else:
                        startup_buffer += part
                        if len(startup_buffer) > 4096:
                            raise Refusal(4, "Oversized startup authorization")
                        if b"\n" in startup_buffer:
                            request = json.loads(startup_buffer)
                            if stop_requested:
                                continue
                            if not ready or request != {"start": args.instance}:
                                raise Refusal(4, "Invalid watcher startup authorization")
                            record["state"] = "running"
                            directory.write(record)
                            worker_end.sendall(("start\t" + args.instance + "\n").encode())
                            authorized = True
                            send(startup, {"ok": True, "instance_id": args.instance, "details": public(record)})
                            selected.unregister(startup)
                            startup.close()
                            startup_open = False
                elif key.data == "worker":
                    part = worker_end.recv(4096)
                    if not part:
                        selected.unregister(worker_end)
                    else:
                        worker_buffer += part
                        if len(worker_buffer) > 4096:
                            raise Refusal(4, "Oversized watcher readiness message")
                        if b"\n" in worker_buffer:
                            expected = "ready\t" + str(worker.pid) + "\t" + args.instance + "\n"
                            if ready or worker_buffer.decode() != expected:
                                raise Refusal(4, "Watcher readiness came from a different process")
                            ready = True
                            send(startup, {"ready": True, "instance_id": args.instance})
    finally:
        # A lost supervisor cannot leave an unmanageable watcher polling.
        # These handles own direct children; no PID is trusted from a file.
        if lifetime_write is not None:
            os.close(lifetime_write)
        if lifetime_read is not None:
            os.close(lifetime_read)
        if cancel_read is not None:
            os.close(cancel_read)
        if cancel_write is not None:
            os.close(cancel_write)
        if worker is not None and worker.poll() is None:
            worker.terminate()
            try:
                worker.wait(timeout=5)
            except subprocess.TimeoutExpired:
                worker.kill()
                worker.wait(timeout=2)
        for name, expected in (("control.fifo", control_identity), ("reply.fifo", reply_identity)):
            if expected is not None:
                info = directory.info(name)
                if info is not None and identity(info) == expected:
                    os.unlink(name, dir_fd=directory.fd)
        if listener is not None:
            listener.close()
        worker_end.close()
        startup.close()
        os.close(args.lock_fd)


def probe_group(args):
    # This anchor remains unreaped until its controller retires the whole
    # probe group. It never contains fallback workers or the watcher itself.
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda _number, _frame: None)
    command = args.command[1:] if args.command and args.command[0] == "--" else args.command
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=args.output_fd,
                             stderr=subprocess.DEVNULL, close_fds=True)
    status = code_of(child.wait())
    print(json.dumps({"exit_code": status}), flush=True)
    sys.stdin.buffer.read()
    return 0


def probe(args):
    if os.getppid() != args.parent or not supervisor_alive():
        return 143
    cancelled = [0]
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda value, _frame: cancelled.__setitem__(0, 128 + value))
    output = os.dup(1)
    anchor = subprocess.Popen(
        [sys.executable, __file__, "probe-group", "--output-fd", str(output), "--"] + args.command,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr,
        close_fds=True, pass_fds=(output,), start_new_session=True)
    os.close(output)
    selected = selectors.DefaultSelector()
    selected.register(anchor.stdout, selectors.EVENT_READ)
    deadline = time.monotonic() + args.timeout if args.timeout else None
    data = b""
    result = 125
    try:
        while True:
            if cancelled[0] or os.getppid() != args.parent or not supervisor_alive():
                result = cancelled[0] or 143
                break
            if deadline is not None and time.monotonic() >= deadline:
                result = 124
                break
            if selected.select(0.05):
                part = os.read(anchor.stdout.fileno(), 4096)
                if not part:
                    break
                data += part
                if len(data) > 4096:
                    break
                if b"\n" in data:
                    response = json.loads(data)
                    value = response.get("exit_code")
                    if type(value) is int and 0 <= value <= 255:
                        result = value
                    break
    finally:
        # Never poll/wait/reap the anchor until group retirement is complete:
        # its live or zombie PID prevents group-ID reuse during both signals.
        # (Reaping it first would free that ID whenever no other member is
        # left, and a later signal could reach a new, unrelated group.)
        anchor.stdin.close()
        for number, grace in ((signal.SIGTERM, 0.2), (signal.SIGKILL, 0)):
            try:
                os.killpg(anchor.pid, number)
            except ProcessLookupError:
                pass
            except PermissionError:
                # macOS refuses (EPERM) a group in which it finds no process to
                # signal, as when the exited anchor's zombie is all that is
                # left; Linux delivers to the zombie. Live members were still
                # signalled. Elsewhere a refusal is a real error.
                if sys.platform != "darwin":
                    raise
            if grace:
                time.sleep(grace)
        anchor.wait(timeout=2)
    return result


def supervisor_alive():
    for name in ("DSR_WATCH_DAEMON_LIFETIME_FD", "DSR_WATCH_DAEMON_CANCEL_READ_FD"):
        value = os.environ.get(name, "")
        if not value.isascii() or not value.isdigit():
            return False
        fd = int(value)
        try:
            if not stat.S_ISFIFO(os.fstat(fd).st_mode) or select.select([fd], [], [], 0)[0]:
                return False
        except (OSError, ValueError):
            return False
    return True


def main():
    parser = argparse.ArgumentParser()
    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("alive")
    for mode in ("start", "status", "stop", "serve"):
        sub = modes.add_parser(mode)
        sub.add_argument("--state-dir", required=True)
        if mode in ("start", "serve"):
            sub.add_argument("--startup-timeout", required=True, type=float)
            sub.add_argument("command", nargs=argparse.REMAINDER)
        if mode == "serve":
            sub.add_argument("--lock-fd", required=True, type=int)
            sub.add_argument("--startup-fd", required=True, type=int)
            sub.add_argument("--instance", required=True)
    sub = modes.add_parser("probe")
    sub.add_argument("--parent", required=True, type=int)
    sub.add_argument("--timeout", required=True, type=float)
    sub.add_argument("command", nargs=argparse.REMAINDER)
    sub = modes.add_parser("probe-group")
    sub.add_argument("--output-fd", required=True, type=int)
    sub.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    os.umask(0o077)
    # A caller can leave SIGCHLD ignored, and that survives exec and Bash. Linux
    # then reaps this process's children by itself: their exit statuses read as
    # 0 (every probe step and the watcher would look successful), and a probe
    # anchor leaves no zombie to hold its group ID while the group is retired.
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    try:
        if args.mode == "alive":
            return 0 if supervisor_alive() else 143
        if args.mode == "probe":
            args.command = args.command[1:] if args.command and args.command[0] == "--" else args.command
            return probe(args)
        if args.mode == "probe-group":
            return probe_group(args)
        if args.mode == "serve":
            return serve(args)
        if fcntl is None or not hasattr(os, "mkfifo") or not hasattr(os, "O_NOFOLLOW"):
            raise Refusal(3, "Watcher daemon requires POSIX pipes and descriptor-safe file access")
        details = start(args) if args.mode == "start" else control(args.state_dir, args.mode)
        details["mode"] = "daemon" if args.mode == "start" else args.mode
        print(json.dumps(details, separators=(",", ":")))
        return 0
    except Refusal as exc:
        if args.mode in ("serve", "probe", "probe-group"):
            print(str(exc), file=sys.stderr)
            return exc.code or 4
        details = {"mode": "daemon" if args.mode == "start" else args.mode,
                   "state": "unknown", "running": None}
        details.update(exc.details)
        if exc.code:
            details["error"] = str(exc)
        print(json.dumps(details, separators=(",", ":")))
        return exc.code
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        if args.mode in ("serve", "probe", "probe-group"):
            print(str(exc), file=sys.stderr)
        else:
            print(json.dumps({"mode": "daemon" if args.mode == "start" else args.mode,
                              "state": "unknown", "running": None, "error": str(exc)}))
        return 4


if __name__ == "__main__":
    raise SystemExit(main())
