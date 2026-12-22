#!/usr/bin/env bash
set -euo pipefail

CAOS_CAS_DIR="${CAOS_CAS_DIR:-/cas}"
TMP_BASE="${TMPDIR:-/tmp}"
RES="$TMP_BASE/caos-macos-swift-router-result"
rm -rf "$RES"
mkdir -p "$RES"

refuse() {
  printf '%s\n' "$1" > "$RES/stdout"
  printf 'refused\n' > "$RES/failed"
  caos put "$RES" "$CAOS_CAS_DIR/out"
  exit 0
}

read_scalar_arg() {
  local name="$1"
  local p="$CAOS_CAS_DIR/args/$name"
  if [ -e "$p" ] || [ -L "$p" ]; then
    caos get "$p"
    cat "$p"
  fi
}

if [ ! -e "$CAOS_CAS_DIR/args/root" ] && [ ! -L "$CAOS_CAS_DIR/args/root" ]; then
  refuse "macos-swift-test requires a 'root' argument naming an imported source-tree layer or directory (e.g. sources/<repo>/01-<name>)"
fi

ROOT_HASH="$(caos hash "$CAOS_CAS_DIR/args/root")"
if ! caos resolve "$ROOT_HASH" "" "$CAOS_CAS_DIR/resolved-tree" 2>/dev/null; then
  refuse "failed to resolve 'root' to a directory tree"
fi
if [ "$(caos kind "$CAOS_CAS_DIR/resolved-tree" 2>/dev/null || true)" != "tree" ]; then
  refuse "root must resolve to a directory tree (e.g. sources/<repo>/01-<name>)"
fi

MODE="$(read_scalar_arg mode)"
if [ -z "$MODE" ]; then
  MODE="test"
fi
case "$MODE" in
  test|build|release-build|release-and-test) ;;
  *)
    refuse "invalid mode '$MODE' (expected one of: test, build, release-build, release-and-test)"
    ;;
esac

RAW_CWD="$(read_scalar_arg cwd)"
case "$RAW_CWD" in
  *$'\n'*|*$'\r'*)
    refuse "cwd must not contain newline characters"
    ;;
  /*)
    refuse "cwd must be a relative path inside root (got '$RAW_CWD')"
    ;;
esac
NORM_CWD="$RAW_CWD"
while [[ "$NORM_CWD" == ./* ]]; do
  NORM_CWD="${NORM_CWD#./}"
done
while [[ "$NORM_CWD" == */ ]]; do
  NORM_CWD="${NORM_CWD%/}"
done
if [ "$NORM_CWD" = "." ]; then
  NORM_CWD=""
fi
if [ -n "$NORM_CWD" ]; then
  IFS='/' read -r -a CWD_PARTS <<< "$NORM_CWD"
  CLEAN_PARTS=()
  for part in "${CWD_PARTS[@]}"; do
    if [ -z "$part" ] || [ "$part" = "." ]; then
      continue
    fi
    if [ "$part" = ".." ]; then
      refuse "cwd must not contain '..' segments (got '$RAW_CWD')"
    fi
    CLEAN_PARTS+=("$part")
  done
  NORM_CWD="$(IFS=/; echo "${CLEAN_PARTS[*]}")"
fi

ONLY="$(read_scalar_arg only)"
case "$ONLY" in
  *$'\n'*|*$'\r'*)
    refuse "only filter must not contain newline characters"
    ;;
esac
if [ -n "$ONLY" ]; then
  if [ -z "${ONLY//[[:space:]]/}" ]; then
    refuse "only filter must not be whitespace-only"
  fi
  case "$ONLY" in
    -*)
      refuse "only filter must not start with '-' (got '$ONLY')"
      ;;
  esac
  if [ "$MODE" = "build" ] || [ "$MODE" = "release-build" ]; then
    refuse "only filter is only valid when mode is 'test' or 'release-and-test'"
  fi
fi

TEST_SALT="$(read_scalar_arg test-salt)"
case "$TEST_SALT" in
  *$'\n'*|*$'\r'*)
    refuse "test-salt must not contain newline characters"
    ;;
esac
if [ -n "$TEST_SALT" ]; then
  if [ "$MODE" = "build" ] || [ "$MODE" = "release-build" ]; then
    refuse "test-salt is only valid when mode is 'test' or 'release-and-test'"
  fi
fi

TREE_HASH="$(caos hash "$CAOS_CAS_DIR/resolved-tree")"
PKG_REL="${NORM_CWD:+$NORM_CWD/}Package.swift"
if ! caos resolve "$TREE_HASH" "$PKG_REL" "$CAOS_CAS_DIR/pkg-swift" 2>/dev/null \
   || [ "$(caos kind "$CAOS_CAS_DIR/pkg-swift" 2>/dev/null || true)" != "blob" ]; then
  refuse "no regular Package.swift found at '$PKG_REL' in root"
fi

EXTRA_ARGS=()
if [ -n "$NORM_CWD" ]; then
  EXTRA_ARGS+=("--cwd=$NORM_CWD")
fi
if [ -n "$ONLY" ]; then
  EXTRA_ARGS+=("--only=$ONLY")
fi
if [ -n "$TEST_SALT" ]; then
  EXTRA_ARGS+=("--test-salt=$TEST_SALT")
fi

REQ="$(caos prepare-request --base:docker=unforged@sha256:0000000000000000000000000000000000000000000000000000000000000000 --required-mac=darwin-arm64/xcode \
  --worker1:@="$CAOS_CAS_DIR/args/macos-worker" \
  --tree:@="$CAOS_CAS_DIR/resolved-tree" \
  --mode="$MODE" \
  "${EXTRA_ARGS[@]}")"
caos run-request-then "$REQ"
