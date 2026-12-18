#!/bin/sh
set -eu

CAOS_CAS_DIR="${CAOS_CAS_DIR:-/cas}"
export CAOS_CAS_DIR

if [ ! -e "$CAOS_CAS_DIR/args/tree" ] && [ ! -L "$CAOS_CAS_DIR/args/tree" ]; then
  echo "macos-swift-test inner worker missing required 'tree' argument" >&2
  exit 1
fi

for arg in mode cwd only test-salt; do
  if [ -e "$CAOS_CAS_DIR/args/$arg" ] || [ -L "$CAOS_CAS_DIR/args/$arg" ]; then
    caos get "$CAOS_CAS_DIR/args/$arg"
  fi
done
caos get -r "$CAOS_CAS_DIR/args/tree"

if ! command -v swift >/dev/null 2>&1; then
  echo "macos-swift-test: 'swift' toolchain not found on PATH ($PATH)" >&2
  exit 1
fi

exec /usr/bin/python3 - <<'PY'
from __future__ import annotations

import hashlib
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

CAOS_CAS_DIR = os.environ.get("CAOS_CAS_DIR", "/cas")
TMP_BASE = os.environ.get("TMPDIR", "/tmp")
RES_DIR = os.path.join(TMP_BASE, "caos-macos-swift-result")
MAX_OUTPUT_CHARS = 100_000
RESOLVE_TIMEOUT_SECS = 300
BUILD_TEST_TIMEOUT_SECS = 900
MIN_WARM_SLOT_FREE_BYTES = 4 * 1024 * 1024 * 1024

RESOLVE_TRANSIENT_INFRA_PATTERNS = (
    "required org/github installation token unavailable",
    "no eligible github app installation",
    "token-broker",
    "could not read username",
    "terminal prompts disabled",
    "fatal: unable to access",
    "could not resolve host",
    "the requested url returned error:",
    "rpc failed",
    "early eof",
    "connection reset by peer",
    "operation timed out",
)

# During `swift build` / `swift test`, unit tests under test (e.g. URLSession loopback tests)
# may legitimately print "Operation timed out" or "Connection reset by peer" on assertion failure.
# Restrict build/test-phase infra exits to explicit git/SwiftPM/token-broker fetch signatures.
BUILD_TRANSIENT_INFRA_PATTERNS = (
    "required org/github installation token unavailable",
    "no eligible github app installation",
    "fatal: could not read username",
    "terminal prompts disabled",
    "fatal: unable to access 'https://",
    "could not resolve host: github.com",
    "the requested url returned error:",
    "error: failed to clone repository",
)

CORRUPT_BUILD_DB_PATTERNS = (
    "unable to open build database",
    "database is locked",
    "database disk image is malformed",
    "malformed or corrupted ast",
    "malformed module",
    "error: accessing build database",
    "manifest.db:",
    "build.db:",
    "is out of date and needs to be rebuilt",
)

LOCAL_MANIFEST_ERR_RE = re.compile(
    r"(error:\s*manifest parse error|/Package\.swift:\d+:\d+:\s*error:)",
    re.IGNORECASE,
)


def read_arg(name: str, default: str = "") -> str:
    p = os.path.join(CAOS_CAS_DIR, "args", name)
    if os.path.lexists(p):
        with open(p, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    return default


def put_result(stdout_text: str, failed_reason: str | None = None) -> None:
    rmtree_force(RES_DIR)
    os.makedirs(RES_DIR, mode=0o700, exist_ok=True)
    if len(stdout_text) > MAX_OUTPUT_CHARS:
        stdout_text = "...[truncated]...\n" + stdout_text[-MAX_OUTPUT_CHARS:]
    if not stdout_text.endswith("\n"):
        stdout_text += "\n"
    with open(os.path.join(RES_DIR, "stdout"), "w", encoding="utf-8") as f:
        f.write(stdout_text)
    if failed_reason is not None:
        with open(os.path.join(RES_DIR, "failed"), "w", encoding="utf-8") as f:
            f.write(failed_reason.strip() + "\n")
    subprocess.run(
        ["caos", "put", RES_DIR, os.path.join(CAOS_CAS_DIR, "out")],
        check=True,
    )


def chmod_tree_writable_no_follow(path: str) -> None:
    try:
        st = os.lstat(path)
    except OSError:
        return
    if stat.S_ISLNK(st.st_mode):
        return
    if stat.S_ISDIR(st.st_mode):
        try:
            os.chmod(path, (st.st_mode & 0o7777) | 0o700)
        except OSError:
            pass
        try:
            entries = os.listdir(path)
        except OSError:
            return
        for name in entries:
            chmod_tree_writable_no_follow(os.path.join(path, name))
    else:
        try:
            os.chmod(path, (st.st_mode & 0o7777) | 0o600)
        except OSError:
            pass


def remove_entry_no_follow(path: str) -> None:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode):
        rmtree_force(path)
    else:
        try:
            os.unlink(path)
        except PermissionError:
            parent = os.path.dirname(path)
            if parent:
                try:
                    pst = os.lstat(parent)
                    if stat.S_ISDIR(pst.st_mode):
                        os.chmod(parent, (pst.st_mode & 0o7777) | 0o700)
                except OSError:
                    pass
            os.unlink(path)


def rmtree_force(path: str) -> None:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode):
        remove_entry_no_follow(path)
        return
    try:
        shutil.rmtree(path)
    except OSError:
        chmod_tree_writable_no_follow(path)
        shutil.rmtree(path, ignore_errors=True)


def sha256_regular_file(path: str) -> bytes:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(131072)
            if not chunk:
                break
            h.update(chunk)
    return h.digest()


def sync_tree_monotonic(src_root: str, dst_root: str, rel_cwd: str, sync_ts: float) -> tuple[int, int]:
    """Mirror `src_root` into `dst_root` strictly via `os.lstat`, preserving only a real
    `$RUN_CWD/.build` directory when `src_root` does not contain a tracked `$REL_CWD/.build`.
    Returns `(kept_files, updated_entries)`.
    """
    preserve_rel_build = os.path.normpath(os.path.join(rel_cwd, ".build")) if rel_cwd else ".build"
    src_has_tracked_build = os.path.lexists(os.path.join(src_root, preserve_rel_build))

    kept = 0
    updated = 0

    def walk_pair(rel_dir: str) -> None:
        nonlocal kept, updated
        src_dir = os.path.join(src_root, rel_dir) if rel_dir else src_root
        dst_dir = os.path.join(dst_root, rel_dir) if rel_dir else dst_root

        try:
            dst_st = os.lstat(dst_dir)
            if not stat.S_ISDIR(dst_st.st_mode):
                remove_entry_no_follow(dst_dir)
                os.makedirs(dst_dir, mode=0o755, exist_ok=True)
            else:
                if (dst_st.st_mode & 0o700) != 0o700:
                    os.chmod(dst_dir, (dst_st.st_mode & 0o7777) | 0o700)
        except FileNotFoundError:
            os.makedirs(dst_dir, mode=0o755, exist_ok=True)

        src_names = set(os.listdir(src_dir))
        dst_names = set(os.listdir(dst_dir))

        for extra in sorted(dst_names - src_names):
            child_rel = os.path.join(rel_dir, extra) if rel_dir else extra
            dst_child = os.path.join(dst_dir, extra)
            if child_rel == preserve_rel_build and not src_has_tracked_build:
                try:
                    bst = os.lstat(dst_child)
                    if stat.S_ISDIR(bst.st_mode):
                        continue
                except FileNotFoundError:
                    pass
            remove_entry_no_follow(dst_child)
            updated += 1

        for name in sorted(src_names):
            child_rel = os.path.join(rel_dir, name) if rel_dir else name
            src_child = os.path.join(src_dir, name)
            dst_child = os.path.join(dst_dir, name)
            src_st = os.lstat(src_child)

            if stat.S_ISDIR(src_st.st_mode):
                walk_pair(child_rel)
            elif stat.S_ISLNK(src_st.st_mode):
                target = os.readlink(src_child)
                if name in dst_names:
                    try:
                        dst_st = os.lstat(dst_child)
                        if stat.S_ISLNK(dst_st.st_mode) and os.readlink(dst_child) == target:
                            kept += 1
                            continue
                    except OSError:
                        pass
                    remove_entry_no_follow(dst_child)
                os.symlink(target, dst_child)
                updated += 1
            elif stat.S_ISREG(src_st.st_mode):
                src_exec = bool(src_st.st_mode & 0o111)
                target_mode = 0o755 if src_exec else 0o644
                if name in dst_names:
                    try:
                        dst_st = os.lstat(dst_child)
                        if (
                            stat.S_ISREG(dst_st.st_mode)
                            and dst_st.st_size == src_st.st_size
                            and bool(dst_st.st_mode & 0o111) == src_exec
                            and (dst_st.st_mode & 0o200) != 0
                            and sha256_regular_file(dst_child) == sha256_regular_file(src_child)
                        ):
                            kept += 1
                            continue
                    except OSError:
                        pass
                    remove_entry_no_follow(dst_child)

                fd, tmp_path = tempfile.mkstemp(prefix=".caos-sync-", dir=dst_dir)
                try:
                    with os.fdopen(fd, "wb") as out_f, open(src_child, "rb") as in_f:
                        shutil.copyfileobj(in_f, out_f, length=131072)
                    os.chmod(tmp_path, target_mode)
                    os.utime(tmp_path, (sync_ts, sync_ts))
                    os.replace(tmp_path, dst_child)
                except BaseException:
                    try:
                        os.unlink(tmp_path)
                    except OSError:
                        pass
                    raise
                updated += 1
            else:
                if name in dst_names:
                    remove_entry_no_follow(dst_child)

    walk_pair("")
    return kept, updated


def run_swift_single_pgid(
    argv: list[str],
    cwd: str,
    timeout_secs: int,
    extra_env: dict[str, str] | None = None,
) -> tuple[int, str]:
    """Execute `argv` inside `caos runner`'s single process group (NO `start_new_session`),
    capturing stdout+stderr into a temporary file in `$TMPDIR` with `close_fds=True` so
    hung descendants never keep `caos runner`'s worker pipes open.
    """
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    os.makedirs(TMP_BASE, mode=0o700, exist_ok=True)
    fd, log_path = tempfile.mkstemp(prefix="caos-swift-cmd-", suffix=".log", dir=TMP_BASE)
    try:
        with os.fdopen(fd, "wb") as log_fh:
            proc = subprocess.Popen(
                argv,
                cwd=cwd,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=log_fh,
                stderr=subprocess.STDOUT,
                close_fds=True,
            )
            try:
                rc = proc.wait(timeout=timeout_secs)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                with open(log_path, "rb") as rf:
                    tail = rf.read().decode("utf-8", errors="replace")[-MAX_OUTPUT_CHARS:]
                sys.stderr.write(
                    f"macos-swift-test timed out after {timeout_secs}s running {' '.join(argv)}\n{tail}\n"
                )
                sys.exit(1)
        with open(log_path, "rb") as rf:
            output = rf.read().decode("utf-8", errors="replace")
        return rc, output
    finally:
        try:
            os.unlink(log_path)
        except OSError:
            pass


def has_resolve_transient_infra_error(output: str) -> bool:
    lower = output.lower()
    return any(pat in lower for pat in RESOLVE_TRANSIENT_INFRA_PATTERNS)


def has_build_transient_infra_error(output: str) -> bool:
    lower = output.lower()
    return any(pat in lower for pat in BUILD_TRANSIENT_INFRA_PATTERNS)


def has_corrupt_build_db(output: str) -> bool:
    lower = output.lower()
    return any(pat in lower for pat in CORRUPT_BUILD_DB_PATTERNS)


def compute_manifest_digest(run_cwd: str) -> str:
    h = hashlib.sha256(b"v1\0")
    pkg_swift = os.path.join(run_cwd, "Package.swift")
    with open(pkg_swift, "rb") as f:
        h.update(f.read())
    pkg_resolved = os.path.join(run_cwd, "Package.resolved")
    try:
        rst = os.lstat(pkg_resolved)
        if stat.S_ISREG(rst.st_mode):
            h.update(b"\0resolved\0")
            with open(pkg_resolved, "rb") as f:
                h.update(f.read())
        else:
            h.update(b"\0no-resolved")
    except FileNotFoundError:
        h.update(b"\0no-resolved")
    return h.hexdigest()


def ensure_packages_resolved(run_cwd: str, spm_cache: str, force: bool = False) -> None:
    build_dir = os.path.join(run_cwd, ".build")
    ws_state = os.path.join(build_dir, "workspace-state.json")
    stamp_file = os.path.join(build_dir, ".caos-resolved-manifest.sha256")
    digest = compute_manifest_digest(run_cwd)

    if not force and os.path.isfile(ws_state) and os.path.isfile(stamp_file):
        try:
            with open(stamp_file, "r", encoding="utf-8") as f:
                if f.read().strip() == digest:
                    return
        except OSError:
            pass

    try:
        os.unlink(stamp_file)
    except OSError:
        pass

    os.makedirs(spm_cache, mode=0o700, exist_ok=True)
    rc, out = run_swift_single_pgid(
        ["swift", "package", "resolve", "--cache-path", spm_cache],
        cwd=run_cwd,
        timeout_secs=RESOLVE_TIMEOUT_SECS,
    )
    if rc == 0:
        os.makedirs(build_dir, mode=0o755, exist_ok=True)
        with open(stamp_file, "w", encoding="utf-8") as f:
            f.write(digest + "\n")
        return

    if LOCAL_MANIFEST_ERR_RE.search(out) and not has_resolve_transient_infra_error(out):
        put_result(
            f"exit: {rc}\nstep: swift package resolve\noutput:\n{out}",
            "swift package resolve failed (invalid Package.swift)",
        )
        sys.exit(0)

    # Wipe local package caches once and retry; if dependency resolution still fails,
    # exit 1 uncached so caosd never memoizes auth/network/cache blips.
    rmtree_force(spm_cache)
    os.makedirs(spm_cache, mode=0o700, exist_ok=True)
    for sub in ("repositories", "checkouts", "workspace-state.json", ".caos-resolved-manifest.sha256"):
        rmtree_force(os.path.join(build_dir, sub))

    rc2, out2 = run_swift_single_pgid(
        ["swift", "package", "resolve", "--cache-path", spm_cache],
        cwd=run_cwd,
        timeout_secs=RESOLVE_TIMEOUT_SECS,
    )
    if rc2 == 0:
        os.makedirs(build_dir, mode=0o755, exist_ok=True)
        with open(stamp_file, "w", encoding="utf-8") as f:
            f.write(digest + "\n")
        return

    if LOCAL_MANIFEST_ERR_RE.search(out2) and not has_resolve_transient_infra_error(out2):
        put_result(
            f"exit: {rc2}\nstep: swift package resolve\noutput:\n{out2}",
            "swift package resolve failed (invalid Package.swift)",
        )
        sys.exit(0)

    sys.stderr.write(
        "macos-swift-test: uncached dependency resolution failure after cache reset:\n"
        + out2[-MAX_OUTPUT_CHARS:]
        + "\n"
    )
    sys.exit(1)


def build_commands(mode: str, spm_cache: str, only: str) -> list[tuple[list[str], dict[str, str]]]:
    if mode == "build":
        return [(["swift", "build", "--cache-path", spm_cache], {})]
    if mode == "release-build":
        return [(["swift", "build", "-c", "release", "--cache-path", spm_cache], {})]
    test_cmd = ["swift", "test", "--cache-path", spm_cache]
    if only:
        test_cmd.extend(["--filter", only])
    test_env = {"NSUnbufferedIO": "YES"}
    if mode == "test":
        return [(test_cmd, test_env)]
    if mode == "release-and-test":
        return [
            (["swift", "build", "-c", "release", "--cache-path", spm_cache], {}),
            (test_cmd, test_env),
        ]
    put_result(f"unsupported mode: {mode}", "invalid mode")
    sys.exit(0)


def main() -> None:
    mode = read_arg("mode", "test").strip() or "test"
    rel_cwd = read_arg("cwd", "").strip().strip("/")
    if rel_cwd == ".":
        rel_cwd = ""
    only = read_arg("only", "")

    src_tree = os.path.join(CAOS_CAS_DIR, "args", "tree")
    src_root = os.path.realpath(src_tree)
    if rel_cwd and (".." in rel_cwd.split("/") or rel_cwd.startswith("/")):
        put_result(f"invalid cwd: {rel_cwd!r}", "refused")
        return

    src_cwd_candidate = os.path.join(src_root, rel_cwd) if rel_cwd else src_root
    src_cwd = os.path.realpath(src_cwd_candidate)
    if src_cwd != src_root and not src_cwd.startswith(src_root + os.sep):
        put_result(f"cwd {rel_cwd!r} escapes root via symlink", "refused")
        return

    pkg_swift_src = os.path.join(src_cwd, "Package.swift")
    try:
        pst = os.lstat(pkg_swift_src)
    except FileNotFoundError:
        put_result(f"Package.swift not found in {rel_cwd or '.'}", "refused")
        return
    if not stat.S_ISREG(pst.st_mode):
        put_result(f"Package.swift at {rel_cwd or '.'} must be a regular file", "refused")
        return

    with open(pkg_swift_src, "r", encoding="utf-8", errors="replace") as f:
        pkg_head = f.read(65536)
    m = re.search(r'name\s*:\s*"([^"]+)"', pkg_head)
    pkg_name = m.group(1).strip() if m else "pkg"
    ws_key = hashlib.sha256(f"{rel_cwd}\0{pkg_name}".encode("utf-8")).hexdigest()[:16]

    slot_cache = os.environ.get("CAOS_SLOT_CACHE_DIR", "").strip()
    spm_cache = os.environ.get("CAOS_SPM_CACHE_DIR", "").strip() or os.path.join(
        TMP_BASE, "caos-spm-cache"
    )

    use_warm_slot = False
    ws_dir = ""
    if slot_cache:
        try:
            os.makedirs(slot_cache, mode=0o700, exist_ok=True)
            st_vfs = os.statvfs(slot_cache)
            free_bytes = st_vfs.f_bavail * st_vfs.f_frsize
            if free_bytes >= MIN_WARM_SLOT_FREE_BYTES:
                use_warm_slot = True
        except OSError:
            use_warm_slot = False

    t_start = time.monotonic()
    if use_warm_slot:
        ws_dir = os.path.join(slot_cache, "workspaces", ws_key)
        work_dir = os.path.join(ws_dir, "work")
        os.makedirs(ws_dir, mode=0o700, exist_ok=True)
        last_used = os.path.join(ws_dir, ".last_used")
        with open(last_used, "w", encoding="utf-8") as f:
            f.write(str(time.time()) + "\n")

        last_ts_file = os.path.join(ws_dir, ".last_sync_ts")
        prev_ts = 0.0
        if os.path.isfile(last_ts_file):
            try:
                with open(last_ts_file, "r", encoding="utf-8") as f:
                    prev_ts = float(f.read().strip())
            except (OSError, ValueError):
                prev_ts = 0.0
        sync_ts = max(time.time(), prev_ts + 0.01)
        kept_files, updated_entries = sync_tree_monotonic(src_root, work_dir, rel_cwd, sync_ts)
        with open(last_ts_file, "w", encoding="utf-8") as f:
            f.write(f"{sync_ts:.6f}\n")
        cache_mode = f"warm-slot (ws={ws_key}, kept={kept_files}, synced={updated_entries})"
    else:
        work_dir = os.path.join(TMP_BASE, "caos-swift-work")
        rmtree_force(work_dir)
        sync_ts = time.time()
        kept_files, updated_entries = sync_tree_monotonic(src_root, work_dir, rel_cwd, sync_ts)
        cache_mode = f"ephemeral (synced={updated_entries})"

    run_cwd = os.path.join(work_dir, rel_cwd) if rel_cwd else work_dir

    ensure_packages_resolved(run_cwd, spm_cache, force=False)
    cmds = build_commands(mode, spm_cache, only)

    final_rc = 0
    combined_logs: list[str] = []

    for attempt in (1, 2):
        final_rc = 0
        combined_logs = []
        need_corrupt_retry = False

        for argv, extra_env in cmds:
            rc, out = run_swift_single_pgid(
                argv,
                cwd=run_cwd,
                timeout_secs=BUILD_TEST_TIMEOUT_SECS,
                extra_env=extra_env,
            )
            combined_logs.append(f"$ {' '.join(argv)}\n{out}")
            if rc != 0:
                if has_build_transient_infra_error(out):
                    sys.stderr.write(
                        "macos-swift-test: uncached transient credential/network error during build:\n"
                        + out[-MAX_OUTPUT_CHARS:]
                        + "\n"
                    )
                    sys.exit(1)
                if attempt == 1 and has_corrupt_build_db(out):
                    need_corrupt_retry = True
                    break
                final_rc = rc
                break

        if not need_corrupt_retry:
            break

        rmtree_force(os.path.join(run_cwd, ".build"))
        rmtree_force(os.path.join(spm_cache, "manifests"))
        ensure_packages_resolved(run_cwd, spm_cache, force=True)

    if use_warm_slot and ws_dir:
        try:
            with open(os.path.join(ws_dir, ".last_sync_ts"), "w", encoding="utf-8") as f:
                f.write(f"{max(sync_ts, time.time()):.6f}\n")
        except OSError:
            pass

    elapsed = time.monotonic() - t_start
    header = f"exit: {final_rc}\nmode: {mode}\ncache: {cache_mode}\nelapsed: {elapsed:.2f}s\noutput:\n"
    body = "\n".join(combined_logs)
    if len(body) > MAX_OUTPUT_CHARS:
        body = "...[truncated]...\n" + body[-MAX_OUTPUT_CHARS:]
    put_result(
        header + body,
        f"macos-swift-test ({mode}) exited with {final_rc}" if final_rc != 0 else None,
    )


if __name__ == "__main__":
    main()
PY
