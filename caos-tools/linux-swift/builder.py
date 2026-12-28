"""A resident builder of caos-tools/linux-swift: at most two for each repository, one call
at a time. Ported from caos-tools/linux-rust/builder.py.

What stays between calls: SwiftPM's cache (XDG_CACHE_HOME) and WORK, the checkout with its
.build/ directories. SwiftPM decides by a file's path and time whether to build it again, so
the checkout stays at one path, and a call replaces only the files whose content differs
from its own tree.
"""

import ctypes
import filecmp
import json
import os
import random
import shutil
import signal
import stat
import subprocess
import tempfile
import threading
import time
from pathlib import Path

CAS = Path(os.environ.get("CAOS_CAS_DIR", "/cas"))
ARGS = CAS / "args"
BASE = Path("/tmp/linux-swift")
WORK = BASE / "work"
BIN = BASE / "bin"
# A cold build and all of a repository's tests fit.
TIMEOUT = float(os.environ.get("LINUX_SWIFT_TIMEOUT", "1500"))
# For each step of our own: a download that hangs must not block the repository's queue.
STEP_TIMEOUT = 600
QUEUE_TIMEOUT = 20
QUEUE_ERRORS = (RuntimeError, OSError, ValueError, subprocess.SubprocessError)
MAX_OUTPUT = 100_000
# Many calls share a machine, and the engine sets no limit, so the command gets only
# this many. Swift still starts one compiler per processor of the machine, and only
# `--jobs` limits them and their memory: a `swift` that comes first in PATH adds it.
MAX_CPUS = 8
# The options of `swift run` that take the next argument as their value, so that this one
# isn't the program's name: verified against `swift run --help-hidden` of Swift 6.3.2.
RUN_VALUE_OPTIONS = """
    --package-path --cache-path --config-path --security-path --scratch-path --build-path
    --multiroot-data-file --destination --experimental-swift-sdks-path --swift-sdks-path
    --toolset --pkg-config-path --package-manager-resources-directory --manifest-cache
    --experimental-prebuilts-download-url --experimental-prebuilts-root-cert --netrc-file
    --resolver-fingerprint-checking --resolver-signing-entity-checking --default-registry-url
    -c --configuration -Xcc -Xswiftc -Xlinker -Xcxx -Xxcbuild -Xbuild-tools-swiftc -Xmanifest
    --triple --sdk --toolchain --arch --experimental-swift-sdk --swift-sdk --sanitize
    --explicit-target-dependency-import-check --build-system -debug-info-format
    --experimental-test-entry-point-path --experimental-lto-mode
    --traits
""".split()
# For .build/ and SwiftPM's cache together. A machine has 200 GB for up to 10 jobs.
MAX_KEPT_BYTES = 15 * 2**30
# /cas keeps every tree that a call fetched, and only a new container clears it.
MAX_CALLS = 100
# The runner stops this container at CAOS_RESIDENT_MAX_SECS, also in the middle of a call.
# Two hours are enough for an idle hour in `caos next` and one more call.
MAX_AGE = float(os.environ.get("CAOS_RESIDENT_MAX_SECS", "43200")) - 7200
TMP = Path("/tmp")  # HOME too
CACHE = Path(os.environ.get("XDG_CACHE_HOME", "/tmp/swiftpm-cache"))
# What stays there between calls, apart from what lay there before the first one.
KEEP_IN_TMP = {"linux-swift", "swiftpm-cache", "darwin-sdk", "darwin-module-cache", ".darwin-sdk.lock"}
LEAVE = 10
queue_reads = 0  # /cas paths are written once
PR_SET_CHILD_SUBREAPER = 36


class Refused(Exception):
    pass


def caos(*args):
    done = subprocess.run(
        ["caos", *map(str, args)], stdout=subprocess.PIPE, text=True, timeout=STEP_TIMEOUT
    )
    if done.returncode:
        raise RuntimeError(f"caos {args[0]} failed with {done.returncode}")
    return done.stdout.strip()


def text_arg(name):
    caos("get", ARGS / name)
    return (ARGS / name).read_text()


def update_queue(change):
    """Apply change to the lines of the call's queue (worker.sh explains them)."""
    global queue_reads
    ref = text_arg("queue")
    # The result waits for this, so a server that hangs must not hold it up for long.
    deadline = time.monotonic() + QUEUE_TIMEOUT

    def ask(*args, codes=(0,)):
        left = max(0.1, deadline - time.monotonic())
        done = subprocess.run(["caos", *map(str, args)], stdout=subprocess.PIPE, text=True, timeout=left)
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
            who = f"linux-swift <linux-swift@caos> {time.time():.0f} +0000"
            commit.write_text(
                f"tree {ask('put-object', 'tree', tree)[1]}\nauthor {who}\ncommitter {who}\n\n"
                + "\n".join(["linux-swift queue", "", *change(lines), ""])
            )
            new = ask("put-object", "commit", commit)[1]
        if ask("ref-set", ref, f"--new={new}", f"--expected={head}", codes=(0, 1))[0] == 0:
            return
        time.sleep(random.uniform(0.1, 0.5))
    raise RuntimeError("other calls were faster every time")


class Sign:
    """Tells the call's queue that it runs, again every minute, and that it has ended.

    Never fails a call: without these lines later calls only choose their builder worse.
    """

    def __init__(self):
        self.ended = threading.Event()
        self.builder = self.thread = None
        if not os.path.lexists(ARGS / "claim"):
            return
        try:
            self.builder, self.name = text_arg("claim").split()
            self.start = int(time.time())
            self.state = "warm" if build_bytes() else "cold"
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
            self.write(self.stayed if stays else self.left)

    def write(self, change):
        try:
            update_queue(change)
        except QUEUE_ERRORS as why:
            print(f"the queue could not be updated: {why}", flush=True)

    def others(self, lines):
        """The lines without this call, and without those that this builder has finished."""
        split = [line.split() for line in lines]
        mine = [i for i, words in enumerate(split) if words[:3] == ["claim", self.builder, self.name]]
        # Calls come in the order of their claims, so those before this one are over.
        over = range(mine[0] + 1) if mine else ()
        return [
            line for i, (line, words) in enumerate(zip(lines, split))
            if words[1] != self.builder or not (words[0] == "runs" or i in over and words[0] == "claim")
        ]

    def running(self, lines):
        call = f"runs {self.builder} {self.name} {self.start} {int(time.time())} {self.state}"
        return [call, *self.others(lines)]

    def left(self, lines):
        return [x for x in self.others(lines) if x.split()[:2] != ["ended", self.builder]]

    def stayed(self, lines):
        return [*self.left(lines), f"ended {self.builder} {int(time.time())}"]


def is_dir(path):
    return path.is_dir() and not path.is_symlink()


def remove(path):
    if is_dir(path):
        shutil.rmtree(path)
    elif os.path.lexists(path):
        path.unlink()


def is_build(path):
    """Whether this is a build folder of SwiftPM."""
    return path.name == ".build" and is_dir(path)


def same(a, b):
    if a.is_symlink() or b.is_symlink():
        return a.is_symlink() and b.is_symlink() and os.readlink(a) == os.readlink(b)
    if not (a.is_file() and b.is_file()):
        return False
    executable = stat.S_IXUSR
    return (a.stat().st_mode & executable) == (b.stat().st_mode & executable) and filecmp.cmp(
        a, b, shallow=False
    )


def sync(tree, work):
    """Make work equal to tree, leaving .build/ and files that are already equal alone.

    A folder that tree doesn't have goes with its .build/: it would get into the saved tree.
    """
    work.mkdir(parents=True, exist_ok=True)
    wanted = {entry.name for entry in tree.iterdir()}
    for entry in list(work.iterdir()):
        if entry.name not in wanted and not is_build(entry):
            remove(entry)
    for source in tree.iterdir():
        dest = work / source.name
        if is_dir(source):
            if not is_dir(dest):
                remove(dest)
            sync(source, dest)
        elif not same(source, dest):
            remove(dest)
            if source.is_symlink():
                dest.symlink_to(os.readlink(source))
            else:
                # Not the source's time: it must be newer than what was built before.
                shutil.copyfile(source, dest)
                dest.chmod(0o755 if source.stat().st_mode & stat.S_IXUSR else 0o644)


def snapshot(work, tree, result):
    """Copy work without new build folders and without new ignored files."""

    def left_out(folder, names):
        def storable(path):
            mode = path.lstat().st_mode
            return stat.S_ISREG(mode) or stat.S_ISDIR(mode) or stat.S_ISLNK(mode)

        out = []
        for path in (Path(folder, name) for name in names):
            # Build folders go even where the repository doesn't ignore them.
            new_build = is_build(path) and not os.path.lexists(tree / path.relative_to(work))
            if path.name == ".git" or new_build or not storable(path):
                out.append(path.name)
        return out

    shutil.copytree(work, result, symlinks=True, ignore=left_out)
    with tempfile.TemporaryDirectory(dir=BASE) as git_dir:
        git = ["git", f"--git-dir={git_dir}", f"--work-tree={result}"]
        subprocess.run([*git, "init", "-q"], check=True)
        ignored = subprocess.run(
            [*git, "ls-files", "--others", "-i", "--exclude-standard", "--directory", "-z"],
            cwd=result, check=True, stdout=subprocess.PIPE,
        ).stdout
    for raw in ignored.split(b"\0"):
        name = os.fsdecode(raw).rstrip("/")
        if name and not os.path.lexists(tree / name):
            remove(result / name)


# On Linux SwiftPM drops the pins of dependencies that a Package.swift has only for
# Apple's systems, and without any it deletes the file. Such a loss is undone; a file
# with a new or changed pin is the command's own work and stays.
def pins(path):
    data = json.loads(path.read_text())
    return (data.get("object") or data)["pins"]


def lost_pins(before, after):
    if not after.is_symlink() and not after.exists():
        return after.parent.is_dir()
    if after.is_symlink() or not after.is_file():
        return False
    old, new = pins(before), pins(after)
    return len(new) < len(old) and all(pin in old for pin in new)


def restore_pins(tree, work):
    """Undo lost pins in work, and return what to tell the caller."""
    notes = []
    for before in tree.rglob("Package.resolved"):
        if before.is_symlink() or not before.is_file():
            continue
        name = before.relative_to(tree)
        try:
            if lost_pins(before, work / name):
                shutil.copyfile(before, work / name)
                notes.append(f"\n[caos-tools/linux-swift: restored {name}, because pins were gone. SwiftPM drops some on Linux; remove dependencies on a Mac]\n")
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            notes.append(f"\n[caos-tools/linux-swift: {name} not compared: {error}]\n")
    return "".join(notes).encode(errors="replace")


def end_leftovers():
    """End what the command left running: it must not reach into the next call.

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


def write_swift():
    """Scan SwiftPM options once, without mistaking `run` program args for options.

    Darwin setup is lazy: portable commands don't start Python or fetch the SDK.
    """
    remove(BIN)
    BIN.mkdir()
    (BIN / "swift").write_text(f"""#!/bin/bash
set -e
swift="{shutil.which("swift")}"
has_jobs= needs_darwin= has_sdks_path= value=
case "${{1:-}}" in
  build|test|run|package) ;;
  sdk) case "${{2:-}}" in ""|-*) exec "$swift" "$@" ;; esac; needs_darwin=yes ;;
  *) exec "$swift" "$@" ;;
esac
for arg in "${{@:2}}"; do
  if [ "$value" ]; then
    if [ "$value" = sdk ]; then
      case "$arg" in darwin-*) needs_darwin=yes ;; esac
    fi
    value=; continue
  fi
  case "$arg" in
    --) break ;;
    -j|--jobs) has_jobs=yes; value=yes ;;
    -j*|--jobs=*) has_jobs=yes ;;
    --swift-sdk|--experimental-swift-sdk) value=sdk ;;
    --swift-sdk=darwin-*|--experimental-swift-sdk=darwin-*) needs_darwin=yes ;;
    --swift-sdks-path|--experimental-swift-sdks-path) has_sdks_path=yes; value=yes ;;
    --swift-sdks-path=*|--experimental-swift-sdks-path=*) has_sdks_path=yes ;;
    {"|".join(RUN_VALUE_OPTIONS)}) value=yes ;;
    -*) ;;
    *) if [ "$1" = run ]; then break; fi ;;
  esac
done
extra=()
case "$1" in
  build|test|run) if [ ! "$has_jobs" ]; then extra+=(--jobs {MAX_CPUS}); fi ;;
esac
if [ "$needs_darwin" ] && [ -e "{ARGS}/sdk" ]; then
  if [ ! -f /tmp/darwin-sdk/.ready ]; then
    caos get "{ARGS}/darwin"
    python3 "{ARGS}/darwin" "{ARGS}/sdk" "$swift"
  fi
  if [ ! "$has_sdks_path" ]; then extra+=(--swift-sdks-path /tmp/darwin-sdk); fi
fi
if [ "$1" = sdk ]; then
  set -- "$1" "$2" "${{extra[@]}}" "${{@:3}}"
else
  set -- "$1" "${{extra[@]}}" "${{@:2}}"
fi
exec "$swift" "$@"
""")
    (BIN / "swift").chmod(0o755)


def run(cmd, cwd, limit):
    """Run cmd and return its exit code and the end of its stdout and stderr."""
    write_swift()
    timed_out = False
    note = b""
    # Only of this thread, and only while it starts the command: every call chooses again.
    allowed = os.sched_getaffinity(0)
    try:
        limit_cpus(allowed)
    except (OSError, ValueError, IndexError) as error:
        # Better a call without the limit than none.
        note = f"[caos-tools/linux-swift: no processor limit: {error}]\n".encode()
    try:
        process = subprocess.Popen(
            ["/bin/bash", "-c", cmd], cwd=cwd, stdin=subprocess.DEVNULL,
            # Swift colours its errors even into a file, so `grep "error: "` would miss them.
            env={**os.environ, "NO_COLOR": "1", "PATH": f"{BIN}:{os.environ['PATH']}"},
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
        err += f"\n[caos-tools/linux-swift: stopped after {limit:.0f}s]\n".encode()
    return code, out, err


def open_up(path):
    """Undo a command's chmod: what it closed could be neither read nor replaced."""
    subprocess.run(["chmod", "-R", "u+rwX", path], check=True, timeout=STEP_TIMEOUT)


def clean_up(keep_in_tmp):
    """Remove what the command left outside the checkout, but not SwiftPM's cache.

    Settings go too, such as ~/.gitconfig and ~/.swiftpm.
    """
    for path in [path for path in TMP.iterdir() if path.name not in keep_in_tmp]:
        # The command runs as our user. What others own, such as the caos command's
        # /tmp/caos-timings.log, is not its leftover.
        if not os.path.lexists(path) or path.lstat().st_uid != os.geteuid():
            continue
        if is_dir(path):
            open_up(path)
        remove(path)
    if is_dir(CACHE):
        open_up(CACHE)


def tree_bytes(top, only=None):
    """The disk use of the files under top, or of those in folders of the name `only`."""
    total = 0
    for folder, _, names in os.walk(top):
        if only is None or only in Path(folder).relative_to(top).parts:
            total += sum(os.lstat(os.path.join(folder, name)).st_blocks * 512 for name in names)
    return total


def build_bytes():
    return tree_bytes(WORK, ".build")


def call(number, result, keep_in_tmp, builder):
    laps, last = [], time.monotonic()
    # Since worker.sh sent the call: behind other calls, or for a place and this container.
    # The two can run on machines whose clocks differ a little.
    if os.path.lexists(ARGS / "sent"):
        laps.append(f"wait {max(0, time.time() - int(text_arg('sent'))):.0f}s")

    def lap(name):
        nonlocal last
        now = time.monotonic()
        laps.append(f"{name} {now - last:.1f}s")
        last = now

    cmd = text_arg("cmd")
    limit = TIMEOUT
    if os.path.lexists(ARGS / "timeout"):
        limit = min(limit, int(text_arg("timeout")))  # worker.sh has checked it
    tree = CAS / f"tree-{number}"
    caos("resolve", caos("hash", ARGS / "root"), "", tree)
    caos("get", "-r", tree)
    lap("fetch")

    cwd = text_arg("cwd") if os.path.lexists(ARGS / "cwd") else ""
    if os.path.isabs(cwd) or ".." in Path(cwd).parts:
        raise Refused(f"cwd must be a relative path inside root (got '{cwd}')")
    if not (tree / cwd).resolve().is_relative_to(tree.resolve()):
        raise Refused(f"cwd '{cwd}' escapes root")
    if not (tree / cwd).is_dir():
        raise Refused(f"cwd '{cwd}' does not exist inside root")

    if build_bytes() + tree_bytes(CACHE) > MAX_KEPT_BYTES:
        remove(WORK)
        remove(CACHE)
    sync(tree, WORK)
    had_build = build_bytes() > 0
    lap("copy")

    code, out, err = run(cmd, WORK / cwd, limit)
    open_up(WORK)
    clean_up(keep_in_tmp)
    lap("command")

    err += restore_pins(tree, WORK)
    saved = BASE / "saved"
    remove(saved)
    snapshot(WORK, tree, saved)
    lap("clean")
    new_tree = CAS / f"new-tree-{number}"
    caos("put", saved, new_tree)
    lap("save")

    cache = f"call {number} of this builder, {'warm' if had_build else 'empty'} .build/"
    if builder:
        cache += f", builder {builder} of 2"
    (result / "stdout").write_bytes(
        b"exit: %d\nstdout:\n%b\nstderr:\n%b\ntiming: %b (%b)\n"
        % (code, out, err, ", ".join(laps).encode(), cache.encode())
    )
    (result / "root").symlink_to(new_tree)


def main():
    if ctypes.CDLL(None).prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0):
        raise SystemExit("cannot become the parent of orphaned processes")
    BASE.mkdir(parents=True, exist_ok=True)
    keep_in_tmp = KEEP_IN_TMP | {path.name for path in TMP.iterdir()}
    started = time.monotonic()
    number = 0
    while True:
        number += 1
        result = BASE / "result"
        remove(result)
        result.mkdir()
        stays = False
        sign = Sign()
        try:
            try:
                call(number, result, keep_in_tmp, sign.builder)
            except Refused as why:
                (result / "stdout").write_text(f"caos-tools/linux-swift: {why}\n")
                (result / "failed").write_text("refused\n")
            caos("put", result, CAS / "out")
            stays = number < MAX_CALLS and time.monotonic() - started <= MAX_AGE
        finally:
            sign.end(stays)
        if not stays:
            return
        status = subprocess.run(["caos", "next"]).returncode
        if status == LEAVE:
            return
        if status:
            raise SystemExit(status)


if __name__ == "__main__":
    main()
