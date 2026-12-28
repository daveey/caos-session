"""One call of caos-tools/linux-dev.

worker.sh sends a call either to one of the four slots, a builder that stays after a call
(it has an `affinity`), or, when all four are busy, to a container of its own (no
`affinity`), which ends with the call.

Only the download caches of CACHES stay between the calls of a slot. The checkout, with its
.venv/ and node_modules/, and everything else in /tmp is gone after each call.
"""

import ctypes
import os
import random
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from pathlib import Path

CAS = Path(os.environ.get("CAOS_CAS_DIR", "/cas"))
ARGS = CAS / "args"
TMP = Path("/tmp")  # HOME too
BASE = TMP / "linux-dev"
WORK = BASE / "work"
# uv's, npm's and Playwright's, as env/flake.nix names them.
CACHES = ("uv-cache", "npm-cache", "ms-playwright")
KEEP_IN_TMP = {BASE.name, *CACHES}
# What else a command can write to and a slot keeps.
OTHER_SCRATCH = (Path("/var/tmp"), Path("/dev/shm"))
# For all caches of a slot together. A machine has 200 GB for up to 10 jobs.
MAX_CACHE_BYTES = int(os.environ.get("LINUX_DEV_CACHE_BYTES", 5 * 2**30))
# Many calls share a machine, and the engine sets no limit. Test runners start one worker
# per processor, so the command gets only this many. That stops accidental load, not a
# command that wants more. Node's os.cpus() and Python's os.cpu_count() still count all.
MAX_CPUS = 8
MAX_OUTPUT = 100_000
STEP_TIMEOUT = 600
QUEUE_TIMEOUT = 20
QUEUE_ERRORS = (RuntimeError, OSError, ValueError, subprocess.SubprocessError)
# /cas keeps every tree that a call fetched, and only a new container clears it.
MAX_CALLS = 100
# The runner stops this container at CAOS_RESIDENT_MAX_SECS, also in the middle of a call.
MAX_AGE = float(os.environ.get("CAOS_RESIDENT_MAX_SECS", "43200")) - 7200
LEAVE = 10
queue_reads = 0  # /cas paths are written once
PR_SET_CHILD_SUBREAPER = 36


class Refused(Exception):
    pass


def caos(*args):
    done = subprocess.run(
        ["caos", *map(str, args)], stdout=subprocess.PIPE, text=True, timeout=STEP_TIMEOUT, check=False
    )
    if done.returncode:
        raise RuntimeError(f"caos {args[0]} failed with {done.returncode}")
    return done.stdout.strip()


def text_arg(name):
    caos("get", ARGS / name)
    return (ARGS / name).read_text()


def update_queue(change):
    """Apply change to the lines of the slots' queue (worker.sh explains them)."""
    global queue_reads
    ref = text_arg("queue")
    # The result waits for this, so a server that hangs must not hold it up for long.
    deadline = time.monotonic() + QUEUE_TIMEOUT

    def ask(*args, codes=(0,)):
        left = max(0.1, deadline - time.monotonic())
        done = subprocess.run(
            ["caos", *map(str, args)], stdout=subprocess.PIPE, text=True, timeout=left, check=False
        )
        if done.returncode not in codes:
            raise RuntimeError(f"caos {args[0]} failed with {done.returncode}")
        return done.returncode, done.stdout.strip()

    while time.monotonic() < deadline:
        queue_reads += 1
        at = CAS / f"queue-{queue_reads}"
        head, text = "absent", ""
        if ask("ref-get", ref, at, codes=(0, 2))[0] == 0:
            head = ask("hash", at)[1]
            text = ask("cat-object", head)[1]
        lines = [x for x in text.splitlines() if x.startswith(("claim ", "runs ", "ended "))]
        with tempfile.TemporaryDirectory(dir=BASE) as folder:
            tree, commit = Path(folder, "tree"), Path(folder, "commit")
            tree.touch()
            who = f"linux-dev <linux-dev@caos> {time.time():.0f} +0000"
            commit.write_text(
                f"tree {ask('put-object', 'tree', tree)[1]}\nauthor {who}\ncommitter {who}\n\n"
                + "\n".join(["linux-dev queue", "", *change(lines), ""])
            )
            new = ask("put-object", "commit", commit)[1]
        if ask("ref-set", ref, f"--new={new}", f"--expected={head}", codes=(0, 1))[0] == 0:
            return
        time.sleep(random.uniform(0.1, 0.5))
    raise RuntimeError("other calls were faster every time")


class Sign:
    """Tells the queue that this slot's call runs, again every minute, and that it has ended.

    Never fails a call: without these lines later calls only choose their slot worse.
    """

    def __init__(self):
        self.ended = threading.Event()
        self.slot = self.thread = None
        if not os.path.lexists(ARGS / "claim"):
            return
        try:
            self.slot, self.name = text_arg("claim").split()
        except QUEUE_ERRORS as why:
            print(f"the queue is not told of this call: {why}", flush=True)
            return
        self.thread = threading.Thread(target=self.renew, daemon=True)
        self.thread.start()

    def renew(self):
        while True:
            self.write(self.running)
            if self.ended.wait(60):
                return

    def end(self, stays):
        if self.thread:
            self.ended.set()
            self.thread.join()
            self.write(self.stayed if stays else self.others)

    def write(self, change):
        try:
            update_queue(change)
        except QUEUE_ERRORS as why:
            print(f"the queue could not be updated: {why}", flush=True)

    def others(self, lines):
        """The lines without those of this call."""
        return [x for x in lines if x.split()[2:3] != [self.name]]

    def running(self, lines):
        return [*self.others(lines), f"runs {self.slot} {self.name} {int(time.time())}"]

    def stayed(self, lines):
        kept = [x for x in self.others(lines) if x.split()[:2] != ["ended", self.slot]]
        return [*kept, f"ended {self.slot} {int(time.time())}"]


def is_dir(path):
    return path.is_dir() and not path.is_symlink()


def open_up(path):
    """Undo a command's chmod: what it closed could be neither read nor removed."""
    subprocess.run(["chmod", "-R", "u+rwX", path], check=True, timeout=STEP_TIMEOUT)


def remove(path):
    if is_dir(path):
        open_up(path)
        shutil.rmtree(path)
    elif os.path.lexists(path):
        path.unlink()


def tree_bytes(top):
    total = 0
    for folder, folders, names in os.walk(top):
        total += sum(os.lstat(os.path.join(folder, name)).st_blocks * 512 for name in folders + names)
    return total


def clean_up(keep_in_tmp):
    """Remove what the command left outside the checkout, but no download cache.

    Settings go too, such as ~/.gitconfig and ~/.npmrc, and ~/.cache.
    """
    leftovers = [path for path in TMP.iterdir() if path.name not in keep_in_tmp]
    for top in OTHER_SCRATCH:
        if is_dir(top):
            leftovers += top.iterdir()
    for path in leftovers:
        # The command runs as our user. What others own, such as the caos command's
        # /tmp/caos-timings.log, is not its leftover.
        if os.path.lexists(path) and path.lstat().st_uid == os.geteuid():
            remove(path)
    caches = [TMP / name for name in CACHES]
    for path in caches:
        if is_dir(path):
            open_up(path)
        else:
            remove(path)  # a link or a file in a cache's place
    if sum(map(tree_bytes, caches)) > MAX_CACHE_BYTES:
        for path in caches:
            remove(path)


def end_leftovers():
    """End what the command left running, such as postgres or Xvfb.

    A daemon can leave its process group, but main() makes this process the parent of
    every orphan below it.
    """
    children = Path(f"/proc/self/task/{os.getpid()}/children")
    while pids := children.read_text().split():
        for pid in map(int, pids):
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)


def busy_times():
    """Processor -> the time that it has worked so far, for all containers of the machine."""
    times = {}
    with open("/proc/stat") as f:
        for line in f:
            name, *fields = line.split()
            if name.startswith("cpu") and name[3:].isdigit():
                # user, nice, system, irq, softirq, steal: all but idle and iowait.
                times[int(name[3:])] = sum(int(fields[i]) for i in (0, 1, 2, 5, 6, 7))
    return times


def limit_cpus(allowed):
    """Keep to the MAX_CPUS least busy of the allowed processors. The command inherits it."""
    if len(allowed) <= MAX_CPUS:
        return
    before = busy_times()
    time.sleep(0.2)
    after = busy_times()
    # In steps of a quarter of the time (5 ticks of 10 ms), and random among equals:
    # calls that start together would otherwise follow the same small differences.
    order = sorted(
        allowed, key=lambda cpu: ((after.get(cpu, 0) - before.get(cpu, 0)) // 5, random.random())
    )
    os.sched_setaffinity(0, order[:MAX_CPUS])


def run(cmd, cwd, limit):
    """Run cmd and return its exit code and the end of its stdout and stderr."""
    timed_out = False
    note = b""
    # Only of this thread, and only while it starts the command: every call chooses again.
    allowed = os.sched_getaffinity(0)
    try:
        limit_cpus(allowed)
    except (OSError, ValueError, IndexError) as error:
        # Better a call without the limit than none.
        note = f"[caos-tools/linux-dev: no processor limit: {error}]\n".encode()
    try:
        process = subprocess.Popen(
            ["/bin/bash", "-c", cmd], cwd=cwd, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        )
    finally:
        os.sched_setaffinity(0, allowed)
    tails = [bytearray(), bytearray(note)]

    def drain(stream, tail):
        while chunk := stream.read1(65536):
            tail.extend(chunk)
            if len(tail) > 2 * MAX_OUTPUT:
                del tail[:-MAX_OUTPUT]

    readers = [
        threading.Thread(target=drain, args=pair, daemon=True)
        for pair in zip((process.stdout, process.stderr), tails)
    ]
    for reader in readers:
        reader.start()
    try:
        code = process.wait(timeout=limit)
    except subprocess.TimeoutExpired:
        code, timed_out = 124, True
    end_leftovers()
    for reader in readers:
        reader.join(timeout=2)
    out, err = (bytes(tail[-MAX_OUTPUT:]) for tail in tails)
    if timed_out:
        err += (
            f"\n[caos-tools/linux-dev: command timed out after {limit}s; "
            "`timeout` allows up to 1500]\n"
        ).encode()
    return code, out, err


def strip_ignored(tree):
    """Remove .git and new .gitignore-matched build outputs from the checkout."""
    remove(WORK / ".git")
    git_dir = BASE / "clean.git"
    remove(git_dir)
    git = ["git", f"--git-dir={git_dir}", f"--work-tree={WORK}"]
    try:
        subprocess.run([*git, "init", "-q"], check=True)
        ignored = subprocess.check_output(
            [*git, "ls-files", "--others", "-i", "--exclude-standard", "--directory", "-z"], cwd=WORK
        )
    except (OSError, subprocess.CalledProcessError) as why:
        print(f"ignored files are saved too: {why}", flush=True)
        return
    for raw in ignored.split(b"\0"):
        name = os.fsdecode(raw).rstrip("/")
        if name and ".." not in name.split("/") and not os.path.lexists(tree / name):
            remove(WORK / name)


def call(number, keyed, keep_in_tmp, slot):
    """Run the call and write its result to BASE/result."""
    laps, last = [], time.monotonic()

    def lap(name):
        nonlocal last
        now = time.monotonic()
        laps.append(f"{name} {now - last:.1f}s")
        last = now

    cmd = text_arg("cmd")
    limit = 300
    if os.path.lexists(ARGS / "timeout"):
        limit = int(text_arg("timeout"))  # worker.sh has checked it
    tree = CAS / f"tree-{number}"
    caos("resolve", caos("hash", ARGS / "root"), "", tree)
    if caos("kind", tree) != "tree":
        raise Refused("resolved root is not a directory tree")
    caos("get", "-r", tree)
    lap("fetch")

    remove(WORK)
    subprocess.run(["cp", "-RP", tree, WORK], check=True)
    subprocess.run(["chmod", "-R", "u+w", WORK], check=True)
    cwd = text_arg("cwd") if os.path.lexists(ARGS / "cwd") else ""
    if os.path.isabs(cwd) or ".." in Path(cwd).parts:
        raise Refused(f"cwd must be a relative path inside root (got '{cwd}')")
    if not (WORK / cwd).is_dir():
        raise Refused(f"cwd '{cwd}' does not exist inside root")
    if not (WORK / cwd).resolve().is_relative_to(WORK.resolve()):
        raise Refused(f"cwd '{cwd}' escapes root")
    lap("copy")

    code, out, err = run(cmd, WORK / cwd, limit)
    # The command may have closed or removed our own folders.
    if not is_dir(BASE):
        remove(BASE)
        BASE.mkdir()
    open_up(BASE)
    clean_up(keep_in_tmp)
    lap("command")

    if not is_dir(WORK):
        raise Refused("the command removed the source tree, so nothing was saved")
    strip_ignored(tree)
    lap("clean")
    new_tree = CAS / f"new-tree-{number}"
    caos("put", WORK, new_tree)
    lap("save")

    place = f"call {number} of this container" if keyed else "own container"
    if slot:
        place = f"slot {slot}, {place}"
    result = BASE / "result"
    remove(result)
    result.mkdir()
    (result / "stdout").write_bytes(
        b"exit: %d\nstdout:\n%b\nstderr:\n%b\ntiming: %b (%b)\n"
        % (code, out, err, ", ".join(laps).encode(), place.encode())
    )
    (result / "root").symlink_to(new_tree)


def main():
    if ctypes.CDLL(None).prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0):
        raise SystemExit("cannot become the parent of orphaned processes")
    keep_in_tmp = KEEP_IN_TMP | {path.name for path in TMP.iterdir()}
    # A call sent past the four busy slots has no key: there is nothing to stay for.
    keyed = os.path.lexists(ARGS / "affinity")
    started = time.monotonic()
    number = 0
    while True:
        number += 1
        remove(BASE)
        BASE.mkdir(parents=True)
        stays = False
        sign = Sign()
        try:
            try:
                call(number, keyed, keep_in_tmp, sign.slot)
            except Refused as why:
                result = BASE / "result"
                remove(result)
                result.mkdir()
                (result / "stdout").write_text(f"{why}\n")
                (result / "failed").write_text("refused\n")
            caos("put", BASE / "result", CAS / "out")
            remove(WORK)
            stays = keyed and number < MAX_CALLS and time.monotonic() - started <= MAX_AGE
        finally:
            sign.end(stays)
        if not stays:
            return
        status = subprocess.run(["caos", "next"], check=False).returncode
        if status == LEAVE:
            return
        if status:
            raise SystemExit(status)


if __name__ == "__main__":
    main()
