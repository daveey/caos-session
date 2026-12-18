#!/bin/sh
set -eu

CAOS_CAS_DIR="${CAOS_CAS_DIR:-/cas}"
TMP_BASE="${TMPDIR:-/tmp}"
RES="$TMP_BASE/caos-macos-result"
rm -rf "$RES"
mkdir -p "$RES"

refuse() {
  printf '%s\n' "$1" > "$RES/stdout"
  printf 'refused\n' > "$RES/failed"
  caos put "$RES" "$CAOS_CAS_DIR/out"
  exit 0
}

if [ ! -e "$CAOS_CAS_DIR/args/root" ]; then
  refuse "macos host tool requires a 'root' argument naming an imported source-tree layer (e.g. sources/<repo>/01-<name>)"
fi

KIND="$(caos kind "$CAOS_CAS_DIR/args/root" 2>/dev/null || true)"
if [ "$KIND" != "commit" ]; then
  refuse "root must name an imported source-tree commit layer (e.g. sources/<repo>/01-<name>), got kind '$KIND'"
fi

if [ ! -e "$CAOS_CAS_DIR/args/cmd" ]; then
  refuse "missing required 'cmd' argument"
fi
caos get "$CAOS_CAS_DIR/args/cmd"
CMD="$(cat "$CAOS_CAS_DIR/args/cmd")"

ROOT_HASH="$(caos hash "$CAOS_CAS_DIR/args/root")"
caos resolve "$ROOT_HASH" "" "$CAOS_CAS_DIR/resolved-root"
if [ "$(caos kind "$CAOS_CAS_DIR/resolved-root")" != "tree" ]; then
  refuse "resolved root is not a directory tree"
fi
caos get -r "$CAOS_CAS_DIR/resolved-root"

WORK="$TMP_BASE/caos-macos-work"
rm -rf "$WORK"
cp -RP "$CAOS_CAS_DIR/resolved-root" "$WORK"
chmod -R u+w "$WORK"

WORK_REAL="$(cd "$WORK" && pwd -P)"
RUN_CWD="$WORK_REAL"
if [ -e "$CAOS_CAS_DIR/args/cwd" ]; then
  caos get "$CAOS_CAS_DIR/args/cwd"
  REL_CWD="$(cat "$CAOS_CAS_DIR/args/cwd")"
  case "$REL_CWD" in
    /*|*..*|"" )
      if [ -n "$REL_CWD" ]; then
        refuse "cwd must be a relative path inside root (got '$REL_CWD')"
      fi
      ;;
    *)
      if [ ! -d "$WORK_REAL/$REL_CWD" ]; then
        refuse "cwd '$REL_CWD' does not exist inside root"
      fi
      RUN_CWD="$(cd "$WORK_REAL/$REL_CWD" && pwd -P)"
      case "$RUN_CWD" in
        "$WORK_REAL"|"$WORK_REAL"/*) ;;
        *) refuse "cwd '$REL_CWD' escapes root" ;;
      esac
      ;;
  esac
fi

OUT_FILE="$TMP_BASE/caos-cmd.stdout"
ERR_FILE="$TMP_BASE/caos-cmd.stderr"
set +e
/usr/bin/python3 - "$RUN_CWD" "$CMD" "$OUT_FILE" "$ERR_FILE" <<'PY'
import ctypes, os, signal, subprocess, sys, threading

cwd, cmd, out_path, err_path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
MAX_BYTES = 100000
TIMEOUT_SECS = 300.0

libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
libc.proc_listpgrppids.argtypes = [ctypes.c_int32, ctypes.c_void_p, ctypes.c_int32]
libc.proc_listpgrppids.restype = ctypes.c_int32

def pgrp_pids(pgid: int) -> set[int]:
    if pgid <= 0:
        return set()
    cap = 256
    while True:
        buf = (ctypes.c_int32 * cap)()
        count = libc.proc_listpgrppids(pgid, ctypes.byref(buf), cap * 4)
        if count <= 0:
            return set()
        if count < cap or cap >= 65536:
            return {int(buf[i]) for i in range(min(count, cap)) if buf[i] > 0}
        cap *= 2

def drain_tail(stream, sink: bytearray) -> None:
    try:
        while True:
            chunk = stream.read(16384)
            if not chunk:
                break
            sink.extend(chunk)
            if len(sink) > MAX_BYTES * 2:
                del sink[:-MAX_BYTES]
    finally:
        try:
            stream.close()
        except OSError:
            pass

pgid = os.getpgrp()
pre_pids = pgrp_pids(pgid) | {os.getpid()}
out_buf = bytearray()
err_buf = bytearray()
rc = 1

proc = subprocess.Popen(
    ["/bin/sh", "-c", cmd],
    cwd=cwd,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    start_new_session=False,
)
t_out = threading.Thread(target=drain_tail, args=(proc.stdout, out_buf), daemon=True)
t_err = threading.Thread(target=drain_tail, args=(proc.stderr, err_buf), daemon=True)
t_out.start()
t_err.start()

timed_out = False
try:
    rc = proc.wait(timeout=TIMEOUT_SECS)
except subprocess.TimeoutExpired:
    timed_out = True
    rc = 124
finally:
    for pid in pgrp_pids(pgid) - pre_pids:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
    except Exception:
        pass
    t_out.join(timeout=2.0)
    t_err.join(timeout=2.0)

if timed_out:
    err_buf.extend(b"\ncaos-macos-worker: command timed out after 300s\n")

with open(out_path, "wb") as f:
    f.write(bytes(out_buf[-MAX_BYTES:]))
with open(err_path, "wb") as f:
    f.write(bytes(err_buf[-MAX_BYTES:]))
sys.exit(rc if 0 <= rc <= 255 else 1)
PY
RC=$?
set -e

# Strip newly created .gitignore-matched build outputs (.build/, DerivedData/,
# *.xcodeproj/, __pycache__/, .DS_Store) that did not exist in the input commit
# tree so `caos put` stays sub-second and `stack-publish` never rejects ignored files.
rm -rf "$WORK/.git"
find "$WORK" -name '.DS_Store' -exec rm -f {} + 2>/dev/null || true
if command -v git >/dev/null 2>&1 && [ -x /usr/bin/python3 ]; then
  CLEAN_GIT="$TMP_BASE/caos-clean.git"
  rm -rf "$CLEAN_GIT"
  if git --git-dir="$CLEAN_GIT" init -q 2>/dev/null; then
    /usr/bin/python3 - "$CLEAN_GIT" "$WORK" "$CAOS_CAS_DIR/resolved-root" <<'PY' || true
import os, shutil, subprocess, sys
git_dir, work, orig = sys.argv[1], sys.argv[2], sys.argv[3]
out = subprocess.check_output(
    ["git", f"--git-dir={git_dir}", f"--work-tree={work}", "ls-files", "--others", "-i", "--exclude-standard", "--directory", "-z"],
)
for raw in out.split(b"\0"):
    if not raw:
        continue
    rel = raw.decode("utf-8", "surrogateescape").rstrip("/")
    if not rel or ".." in rel.split("/"):
        continue
    orig_path = os.path.join(orig, rel)
    work_path = os.path.join(work, rel)
    if os.path.lexists(orig_path) or not os.path.lexists(work_path):
        continue
    if os.path.isdir(work_path) and not os.path.islink(work_path):
        shutil.rmtree(work_path, ignore_errors=True)
    else:
        try:
            os.unlink(work_path)
        except OSError:
            pass
PY
  fi
  rm -rf "$CLEAN_GIT"
fi

caos put "$WORK" "$CAOS_CAS_DIR/newtree"

{
  printf 'exit: %s\nstdout:\n' "$RC"
  tail -c 100000 "$OUT_FILE"
  printf '\nstderr:\n'
  tail -c 100000 "$ERR_FILE"
  printf '\n'
} > "$RES/stdout"

ln -s "$CAOS_CAS_DIR/newtree" "$RES/root"
caos put "$RES" "$CAOS_CAS_DIR/out"
