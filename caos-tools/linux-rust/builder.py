"""The resident builder of caos-tools/linux-rust: one per repository, one call at a time.

What stays between calls: crates and toolchains (CARGO_HOME, RUSTUP_HOME), and WORK, the
checkout with its target/ directories. Cargo decides by a file's path and time whether to
build it again, so the checkout stays at one path, and a call replaces only the files
whose content differs from its own tree.
"""

import ctypes
import filecmp
import os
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
MAX_OUTPUT = 100_000
# A machine has 200 GB for up to 8 jobs, images and builds.
MAX_TARGET_BYTES = 15 * 2**30
# /cas keeps every tree that a call fetched, and only a new container clears it.
MAX_CALLS = 100
LEAVE = 10
PR_SET_CHILD_SUBREAPER = 36


class Refused(Exception):
    pass


def caos(*args):
    done = subprocess.run(["caos", *map(str, args)], stdout=subprocess.PIPE, text=True)
    if done.returncode:
        raise RuntimeError(f"caos {args[0]} failed with {done.returncode}")
    return done.stdout.strip()


def text_arg(name):
    caos("get", ARGS / name)
    return (ARGS / name).read_text()


def is_dir(path):
    return path.is_dir() and not path.is_symlink()


def remove(path):
    if is_dir(path):
        shutil.rmtree(path)
    elif os.path.lexists(path):
        path.unlink()


def is_target(path):
    """Whether a directory is cargo's own: cargo marks each target/ with this file."""
    return path.name == "target" and is_dir(path) and (path / "CACHEDIR.TAG").is_file()


def same(a, b):
    if a.is_symlink() or b.is_symlink():
        return a.is_symlink() and b.is_symlink() and os.readlink(a) == os.readlink(b)
    if not (a.is_file() and b.is_file()):
        return False
    executable = stat.S_IXUSR
    return (a.stat().st_mode & executable) == (b.stat().st_mode & executable) and filecmp.cmp(
        a, b, shallow=False
    )


def keeps_target(path):
    """Remove everything under path except cargo's target/ directories."""
    kept = False
    for entry in list(path.iterdir()):
        if is_target(entry) or (is_dir(entry) and keeps_target(entry)):
            kept = True
        else:
            remove(entry)
    return kept


def sync(tree, work):
    """Make work equal to tree, leaving target/ and files that are already equal alone."""
    work.mkdir(parents=True, exist_ok=True)
    wanted = {entry.name for entry in tree.iterdir()}
    for entry in list(work.iterdir()):
        if entry.name in wanted or is_target(entry):
            continue
        if not (is_dir(entry) and keeps_target(entry)):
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
    """Copy work without target/ and without ignored files that tree doesn't have."""

    def cargo_targets(folder, names):
        return [name for name in names if is_target(Path(folder, name)) or name == ".git"]

    shutil.copytree(work, result, symlinks=True, ignore=cargo_targets)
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


def run(cmd, cwd):
    """Run cmd and return its exit code and the end of its stdout and stderr."""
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
        code = process.wait(timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        code = 124
    end_leftovers()
    for reader in readers:
        reader.join(timeout=2)
    out, err = (bytes(tail[-MAX_OUTPUT:]) for tail in tails)
    if code == 124:
        err += f"\n[caos-tools/linux-rust: stopped after {TIMEOUT:.0f}s]\n".encode()
    return code, out, err


def prepare_rustup(cwd):
    """Give rustup a default toolchain if the repository names none."""
    named = any(
        (folder / name).is_file()
        for folder in (cwd, *cwd.parents)
        for name in ("rust-toolchain.toml", "rust-toolchain")
    )
    commands = [["rustup", "set", "profile", "minimal"]]
    # Once per container: a second install could bring a newer version and empty the cache.
    installed = BASE / "default-toolchain"
    if not named and not installed.exists():
        parts = ["-c", "clippy", "-c", "rustfmt", "-t", "wasm32-wasip1"]
        commands += [
            ["rustup", "toolchain", "install", "stable", *parts],
            ["rustup", "default", "stable"],
        ]
    for command in commands:
        subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
    if not named:
        installed.touch()


def target_bytes():
    total = 0
    for folder, _, names in os.walk(WORK):
        if "target" in Path(folder).relative_to(WORK).parts:
            total += sum(os.lstat(os.path.join(folder, name)).st_blocks * 512 for name in names)
    return total


def call(number, result):
    laps, last = [], time.monotonic()

    def lap(name):
        nonlocal last
        now = time.monotonic()
        laps.append(f"{name} {now - last:.1f}s")
        last = now

    cmd = text_arg("cmd")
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
    had_target = WORK.exists() and target_bytes() > 0
    sync(tree, WORK)
    lap("copy")
    prepare_rustup(WORK / cwd)
    lap("toolchain")

    code, out, err = run(cmd, WORK / cwd)
    lap("command")

    saved = BASE / "saved"
    remove(saved)
    snapshot(WORK, tree, saved)
    lap("clean")
    new_tree = CAS / f"new-tree-{number}"
    caos("put", saved, new_tree)
    lap("save")

    cache = f"call {number} of this builder, {'warm' if had_target else 'empty'} target/"
    (result / "stdout").write_bytes(
        b"exit: %d\nstdout:\n%b\nstderr:\n%b\ntiming: %b (%b)\n"
        % (code, out, err, ", ".join(laps).encode(), cache.encode())
    )
    (result / "root").symlink_to(new_tree)


def main():
    # Containers start with 1,024 open files, too few for cogorad's tests.
    _, most = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (min(most, 65536), most))
    if ctypes.CDLL(None).prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0):
        raise SystemExit("cannot become the parent of orphaned processes")
    BASE.mkdir(parents=True, exist_ok=True)
    number = 0
    while True:
        number += 1
        result = BASE / "result"
        remove(result)
        result.mkdir()
        try:
            call(number, result)
        except Refused as why:
            (result / "stdout").write_text(f"caos-tools/linux-rust: {why}\n")
            (result / "failed").write_text("refused\n")
        caos("put", result, CAS / "out")
        if number >= MAX_CALLS:
            return
        status = subprocess.run(["caos", "next"]).returncode
        if status == LEAVE:
            return
        if status:
            raise SystemExit(status)


if __name__ == "__main__":
    main()
