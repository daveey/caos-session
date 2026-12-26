#!/usr/bin/env bash
set -euo pipefail

CAOS_CAS_DIR="${CAOS_CAS_DIR:-/cas}"
TMP_BASE="${TMPDIR:-/tmp}"
RES="$TMP_BASE/caos-linux-swift-result"
rm -rf "$RES"
mkdir -p "$RES"

# Seconds since the last call, for the timing line: a slow call says where its
# time went (reading the tree, the command itself, or writing the result).
now_ms() { local ns; ns="$(date +%s%N)"; printf '%s' "$((ns / 1000000))"; }
LAP_MS="$(now_ms)"
lap() {
  local now ms
  now="$(now_ms)"
  ms=$((now - LAP_MS))
  LAP_MS="$now"
  printf -v "$1" '%d.%ds' "$((ms / 1000))" "$((ms % 1000 / 100))"
}

refuse() {
  printf '%s\n' "$1" > "$RES/stdout"
  printf 'refused\n' > "$RES/failed"
  caos put "$RES" "$CAOS_CAS_DIR/out"
  exit 0
}

if [ ! -e "$CAOS_CAS_DIR/args/root" ]; then
  refuse "caos-tools/linux-swift requires a 'root' argument naming an imported source-tree layer (e.g. sources/<repo>/01-<name>)"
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

# A cold build and all of a repository's tests fit.
TIMEOUT="${LINUX_SWIFT_TIMEOUT:-1500}"

ROOT_HASH="$(caos hash "$CAOS_CAS_DIR/args/root")"
caos resolve "$ROOT_HASH" "" "$CAOS_CAS_DIR/resolved-root"
if [ "$(caos kind "$CAOS_CAS_DIR/resolved-root")" != "tree" ]; then
  refuse "resolved root is not a directory tree"
fi
caos get -r "$CAOS_CAS_DIR/resolved-root"
lap T_FETCH

WORK="$TMP_BASE/caos-linux-swift-work"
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

lap T_COPY
OUT_FILE="$TMP_BASE/caos-linux-swift.stdout"
ERR_FILE="$TMP_BASE/caos-linux-swift.stderr"
RC_FILE="$TMP_BASE/caos-linux-swift.rc"

python3 - "$RUN_CWD" "$CMD" "$OUT_FILE" "$ERR_FILE" "$RC_FILE" "$TIMEOUT" <<'PY'
import os, signal, subprocess, sys, threading

run_cwd, cmd, out_path, err_path, rc_path = sys.argv[1:6]
limit = int(sys.argv[6])
MAX_BYTES = 100_000
out_buf = bytearray()
err_buf = bytearray()

def drain(stream, sink):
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

proc = subprocess.Popen(
    ["/bin/bash", "-c", cmd],
    cwd=run_cwd,
    # Swift colours its errors even into a file, so `grep "error: "` would miss them.
    env={**os.environ, "NO_COLOR": "1"},
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    start_new_session=True,
)
t_out = threading.Thread(target=drain, args=(proc.stdout, out_buf), daemon=True)
t_err = threading.Thread(target=drain, args=(proc.stderr, err_buf), daemon=True)
t_out.start()
t_err.start()

timed_out = False
try:
    rc = proc.wait(timeout=limit)
except subprocess.TimeoutExpired:
    timed_out = True
    rc = 124
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        pass
    proc.wait()

t_out.join(timeout=2.0)
t_err.join(timeout=2.0)
if timed_out:
    err_buf.extend(
        f"\n[caos-tools/linux-swift: stopped after {limit}s]\n".encode()
    )

with open(out_path, "wb") as f:
    f.write(bytes(out_buf[-MAX_BYTES:]))
with open(err_path, "wb") as f:
    f.write(bytes(err_buf[-MAX_BYTES:]))
with open(rc_path, "w") as f:
    f.write(str(rc))
PY

RC="$(cat "$RC_FILE")"
lap T_COMMAND

# Strip .git and newly created .gitignore-matched build outputs (.venv/,
# node_modules/, __pycache__/, .pytest_cache/, .ruff_cache/) that did not exist
# in the input commit tree so `caos put` stays sub-second and clean.
rm -rf "$WORK/.git"
# Build folders go even where the repository doesn't ignore them.
while IFS= read -r -d '' build; do
  if [ ! -e "$CAOS_CAS_DIR/resolved-root/${build#"$WORK"/}" ]; then rm -rf "$build"; fi
done < <(find "$WORK" -name .build -type d -prune -print0)
# SwiftPM deletes this file when a Package.swift has no dependency left on Linux.
while IFS= read -r -d '' pins; do
  rel="${pins#"$CAOS_CAS_DIR/resolved-root/"}"
  if [ -d "$WORK/$(dirname "$rel")" ] && [ ! -e "$WORK/$rel" ]; then cp -P "$pins" "$WORK/$rel"; fi
done < <(find "$CAOS_CAS_DIR/resolved-root" -name Package.resolved -type f -print0)
if command -v git >/dev/null 2>&1; then
  CLEAN_GIT="$TMP_BASE/caos-clean.git"
  rm -rf "$CLEAN_GIT"
  if git --git-dir="$CLEAN_GIT" init -q 2>/dev/null; then
    python3 - "$CLEAN_GIT" "$WORK" "$CAOS_CAS_DIR/resolved-root" <<'PY' || true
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

lap T_CLEAN
caos put "$WORK" "$CAOS_CAS_DIR/newtree"
lap T_SAVE

{
  printf 'exit: %s\nstdout:\n' "$RC"
  cat "$OUT_FILE"
  printf '\nstderr:\n'
  cat "$ERR_FILE"
  printf '\ntiming: fetch %s, copy %s, command %s, clean %s, save %s\n' \
    "$T_FETCH" "$T_COPY" "$T_COMMAND" "$T_CLEAN" "$T_SAVE"
} > "$RES/stdout"

ln -s "$CAOS_CAS_DIR/newtree" "$RES/root"
caos put "$RES" "$CAOS_CAS_DIR/out"
