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
(cd "$RUN_CWD" && /bin/sh -c "$CMD") >"$OUT_FILE" 2>"$ERR_FILE"
RC=$?
set -e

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
