"""A resident builder of caos-tools/linux-rust: at most three for each queue of a repository,
one call at a time.

What stays between calls: crates and toolchains (CARGO_HOME, RUSTUP_HOME), and WORK, the
checkout with its target/ directories. Cargo decides by a file's path and time whether to
build it again, so the checkout stays at one path, and a call replaces only the files
whose content differs from its own tree.
"""

import ctypes
import filecmp
import os
import random
import re
import resource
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
BASE = Path("/tmp/linux-rust")
WORK = BASE / "work"
TIMEOUT = float(os.environ.get("LINUX_RUST_TIMEOUT", "1500"))
# For each step of our own: a download that hangs must not block the repository's queue.
STEP_TIMEOUT = 600
QUEUE_TIMEOUT = 20
QUEUE_ERRORS = (RuntimeError, OSError, ValueError, subprocess.SubprocessError)
MAX_OUTPUT = 100_000
# A machine has 200 GB for up to 10 jobs, images and builds.
MAX_TARGET_BYTES = 15 * 2**30
# What a call may add to the session. Each file is sent on its own, and the server reads
# all of them again for a root that isn't a source tree.
MAX_NEW_BYTES = 512 * 2**20
MAX_NEW_FILES = 20_000
# /cas keeps every tree that a call fetched, and only a new container clears it.
MAX_CALLS = 100
# The runner stops this container at CAOS_RESIDENT_MAX_SECS, also in the middle of a call.
# Two hours are enough for an idle hour in `caos next` and one more call.
MAX_AGE = float(os.environ.get("CAOS_RESIDENT_MAX_SECS", "43200")) - 7200
TMP = Path("/tmp")  # HOME too
CARGO_HOME = Path(os.environ.get("CARGO_HOME", "/tmp/cargo"))
RUSTUP_HOME = Path(os.environ.get("RUSTUP_HOME", "/tmp/rustup"))
# What stays there between calls, apart from what lay there before the first one.
KEEP_IN_TMP = {"linux-rust", "cargo", "rustup", "uv-cache", "npm-cache"}
KEEP_IN_CARGO_HOME = {"registry", "git", ".global-cache", ".package-cache", ".package-cache-mutate"}
# What cargo and its tests print when they failed, also in colour.
CARGO_FAILED = re.compile(
    rb"^(?:\x1b\[[0-9;]*m)*(?:error(?:\x1b\[[0-9;]*m)*:(?:\x1b\[[0-9;]*m)* (?:(?:doc)?test failed, to rerun"
    rb"|\d+ targets? failed|could not compile|failed to run custom build command|test run failed)"
    rb"|test result: (?:\x1b\[[0-9;]*m)*FAILED)"
    # cargo-nextest indents these.
    rb"|^(?:\x1b\[[0-9;]*m| )*(?:FAIL(?:\x1b\[[0-9;]*m)* \["
    rb"|Summary(?:\x1b\[[0-9;]*m)* \[[^\n]*failed)",
    re.MULTILINE,
)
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
        lines = [
            x for x in text.splitlines()
            if x.startswith(("claim ", "runs ", "ended ", "freed ", "waited ", "waiter "))
        ]
        with tempfile.TemporaryDirectory(dir=BASE) as folder:
            tree, commit = Path(folder, "tree"), Path(folder, "commit")
            tree.touch()
            who = f"linux-rust <linux-rust@caos> {time.time():.0f} +0000"
            commit.write_text(
                f"tree {ask('put-object', 'tree', tree)[1]}\nauthor {who}\ncommitter {who}\n\n"
                + "\n".join(["linux-rust queue", "", *change(lines), ""])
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
            self.state = "warm" if target_bytes() else "cold"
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
            # `waited` and `waiter` lines have no builder column.
            if words[0] in ("waited", "waiter") or words[1] != self.builder
            or not (words[0] in ("runs", "freed") or i in over and words[0] == "claim")
        ]

    def running(self, lines):
        call = f"runs {self.builder} {self.name} {self.start} {int(time.time())} {self.state}"
        return [call, *self.others(lines)]

    def clean(self, lines):
        return [x for x in self.others(lines) if x.split()[:2] != ["ended", self.builder]]

    def left(self, lines):
        return [*self.clean(lines), f"freed {self.builder} {int(time.time())}"]

    def stayed(self, lines):
        return [*self.clean(lines), f"ended {self.builder} {int(time.time())}"]


def is_dir(path):
    return path.is_dir() and not path.is_symlink()


def remove(path):
    if is_dir(path):
        shutil.rmtree(path)
    elif os.path.lexists(path):
        path.unlink()


def is_target(path):
    """Whether a directory is cargo's own, whatever its name, by the files cargo puts there.

    With CARGO_TARGET_DIR=target/web they are in target/web. A target/ that holds nothing
    but such directories counts too.
    """
    if not is_dir(path):
        return False
    # Cargo marks only a directory that it made itself, but keeps this file in every one.
    if (path / ".rustc_info.json").is_file():
        return True
    tag = path / "CACHEDIR.TAG"
    if tag.is_file():
        with tag.open("rb") as file:
            return b"cargo" in file.read(4096)
    inside = list(path.iterdir()) if path.name == "target" else []
    return bool(inside) and all(map(is_target, inside))


def stays(path):
    """Whether a directory that the next tree doesn't have is kept: target/ and target/web.

    Under any other name it could be in the way of that call, as crates/out would be of
    a workspace with the members `crates/*`.
    """
    return "target" in (path.name, path.parent.name) and is_target(path)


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
    """Make work equal to tree, leaving target/ and files that are already equal alone.

    A folder that tree doesn't have goes with its target/: an empty crates/old would
    still match a workspace's `crates/*`, and it would get into the saved tree.
    """
    work.mkdir(parents=True, exist_ok=True)
    wanted = {entry.name for entry in tree.iterdir()}
    for entry in list(work.iterdir()):
        if entry.name not in wanted and not stays(entry):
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
    """Copy work without what is new in cargo's folders and without new ignored files.

    Returns the paths left out of cargo's folders that the caller may miss: those not in
    a target/, and those beside files of tree. What looks like cargo's own comes last.
    """
    ours = set()  # cargo's folders that tree has files in
    unexpected = []

    def left_out(folder, names):
        def storable(path):
            mode = path.lstat().st_mode
            return stat.S_ISREG(mode) or stat.S_ISDIR(mode) or stat.S_ISLNK(mode)

        out = []
        for path in (Path(folder, name) for name in names):
            if path.name == ".git" or not storable(path):
                out.append(path.name)
            elif Path(folder) in ours or is_target(path):
                inside = path.relative_to(work)
                if os.path.lexists(tree / inside):
                    ours.add(path)
                else:
                    out.append(path.name)
                    if "target" not in inside.parts or Path(folder) in ours:
                        unexpected.append(str(inside))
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
    own = {"debug", "release", "doc", "CACHEDIR.TAG"}
    return sorted(unexpected, key=lambda p: Path(p).name in own or Path(p).name.startswith("."))


def new_files(tree, saved):
    """The number and bytes of new files, and of others whose size is another, and which
    folders use up most of the limits."""
    count = size = 0
    folders = {}
    for folder, subfolders, names in os.walk(saved):
        here = Path(folder).relative_to(saved)
        links = [name for name in subfolders if os.path.islink(os.path.join(folder, name))]
        for name in names + links:
            length = os.lstat(os.path.join(folder, name)).st_size
            before = tree / here / name
            if os.path.lexists(before) and os.lstat(before).st_size == length:
                continue
            count += 1
            size += length
            top = "/".join(here.parts[:3]) or "the top folder"
            folders[top] = folders.get(top, 0) + length / MAX_NEW_BYTES + 1 / MAX_NEW_FILES
    return count, size, sorted(folders, key=folders.get, reverse=True)[:3]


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


def run(cmd, cwd, limit):
    """Run cmd and return its exit code and the end of its stdout and stderr."""
    timed_out = False
    process = subprocess.Popen(
        ["/bin/bash", "-c", cmd], cwd=cwd, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
    )
    tails = [bytearray(), bytearray()]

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
        err += f"\n[caos-tools/linux-rust: stopped after {limit:.0f}s]\n".encode()
    return code, out, err


def open_up(path):
    """Undo a command's chmod: what it closed could be neither read nor replaced."""
    subprocess.run(["chmod", "-R", "u+rwX", path], check=True, timeout=STEP_TIMEOUT)


def clean_up(keep_in_tmp):
    """Remove what the command left outside the checkout, but no crates and toolchains.

    Settings go too, such as ~/.gitconfig, cargo's config.toml and rustup's default.
    """
    leftovers = [path for path in TMP.iterdir() if path.name not in keep_in_tmp]
    if CARGO_HOME.is_dir():
        leftovers += [p for p in CARGO_HOME.iterdir() if p.name not in KEEP_IN_CARGO_HOME]
    leftovers.append(RUSTUP_HOME / "settings.toml")
    for path in leftovers:
        # The command runs as our user. What others own, such as the caos command's
        # /tmp/caos-timings.log, is not its leftover.
        if not os.path.lexists(path) or path.lstat().st_uid != os.geteuid():
            continue
        if is_dir(path):
            open_up(path)
        remove(path)


def rustup(*args, cwd, check=True):
    done = subprocess.run(
        ["rustup", *args], cwd=cwd, check=check, timeout=STEP_TIMEOUT,
        stdout=subprocess.DEVNULL, stderr=None if check else subprocess.DEVNULL,
    )
    return done.returncode == 0


def prepare_rustup(cwd):
    """Set rustup up afresh, with clippy and rustfmt for every toolchain."""
    rustup("set", "profile", "minimal", cwd=cwd)
    named = any(
        (folder / name).is_file()
        for folder in (cwd, *cwd.parents)
        for name in ("rust-toolchain.toml", "rust-toolchain")
    )
    if named:
        # Without a check: the command itself reports a toolchain that doesn't work.
        if not rustup("which", "cargo", cwd=cwd, check=False):
            rustup("toolchain", "install", cwd=cwd, check=False)
        for program, component in (("cargo-clippy", "clippy"), ("rustfmt", "rustfmt")):
            if not rustup("which", program, cwd=cwd, check=False):
                rustup("component", "add", component, cwd=cwd, check=False)
        return
    # Once per container: a second install could bring a newer version and empty the cache.
    installed = BASE / "default-toolchain"
    if not installed.exists():
        parts = ["-c", "clippy", "-c", "rustfmt", "-t", "wasm32-wasip1"]
        rustup("toolchain", "install", "stable", *parts, cwd=cwd)
        installed.touch()
    rustup("default", "stable", cwd=cwd)


def target_bytes():
    total = 0
    for folder, _, names in os.walk(WORK):
        if "target" in Path(folder).relative_to(WORK).parts:
            total += sum(os.lstat(os.path.join(folder, name)).st_blocks * 512 for name in names)
    return total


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
        raise Refused(f"cwd '{cwd}' leaves root")
    if not (tree / cwd).is_dir():
        raise Refused(f"cwd '{cwd}' does not exist inside root")

    if target_bytes() > MAX_TARGET_BYTES:
        shutil.rmtree(WORK)
    sync(tree, WORK)
    had_target = any(stays(Path(folder, name)) for folder, names, _ in os.walk(WORK) for name in names)
    lap("copy")
    prepare_rustup(WORK / cwd)
    lap("toolchain")

    code, out, err = run(cmd, WORK / cwd, limit)
    open_up(WORK)
    clean_up(keep_in_tmp)
    lap("command")

    saved = BASE / "saved"
    remove(saved)
    unexpected = snapshot(WORK, tree, saved)
    count, size, folders = new_files(tree, saved)
    lap("clean")
    new_tree = CAS / f"new-tree-{number}"
    files = f"{count} new or resized files, {size / 2**20:.1f} MB"
    failure = notes = ""
    if unexpected:
        more = f" and {len(unexpected) - 5} more" if len(unexpected) > 5 else ""
        notes = (
            f"[caos-tools/linux-rust: not saved, because in cargo's own folders:"
            f" {', '.join(unexpected[:5])}{more}. Copy what you need out of them.]\n"
        )
    if count > MAX_NEW_FILES or size > MAX_NEW_BYTES:
        failure = (
            f"FAILED: NOTHING WAS SAVED to the session, also no changed file. The command left"
            f" {files}, most of it in {', '.join(folders)}. The limit is {MAX_NEW_FILES} files"
            f" and {MAX_NEW_BYTES / 2**20:.0f} MB. Remove or restore them at the end of the"
            f" command, write them to /tmp, or name their folder in .gitignore.\n"
        )
        # At both ends: a long output is cut at its start.
        notes += failure
        (result / "failed").write_text("too many new files to save\n")
        lap("save")
        laps[-1] = f"NOT SAVED: {files}"
    else:
        caos("put", saved, new_tree)
        lap("save")
        if count:
            laps[-1] += f" for {files}"

    cache = f"call {number} of this builder, {'warm' if had_target else 'empty'} target/"
    if builder:
        cache += f", builder {builder} of 3"
    if code == 0 and CARGO_FAILED.search(out + b"\n" + err):
        # `cargo test | tail` and `cargo test; echo done` lose cargo's exit code.
        # Only a hint: some tests fail on purpose, and `| grep` can hide the text.
        notes += (
            "[caos-tools/linux-rust: exit code 0, but the output shows a failed build or test. If it"
            " wasn't meant to fail: a pipe or a later command hides cargo's exit code. Use"
            " `set -o pipefail` when you pipe a test.]\n"
        )
        cache += ", cargo printed a failure"
    (result / "stdout").write_bytes(
        b"%bexit: %d\nstdout:\n%b\nstderr:\n%b\n%btiming: %b (%b)\n"
        # A path need not be UTF-8.
        % (
            failure.encode(errors="replace"), code, out, err, notes.encode(errors="replace"),
            ", ".join(laps).encode(), cache.encode(),
        )
    )
    if not failure:
        (result / "root").symlink_to(new_tree)


def main():
    # Containers start with 1,024 open files, too few for cogorad's tests.
    _, most = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (min(most, 65536), most))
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
                (result / "stdout").write_text(f"caos-tools/linux-rust: {why}\n")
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
