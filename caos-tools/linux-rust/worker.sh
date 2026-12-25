#!/usr/bin/env bash
# caos-tools/linux-rust: sends the call to the builder of its repository.
#
# The builder (builder.py) is a resident worker: its container stays after a call, with
# the crates and target/ in it, and the server hands it every later call that has the
# same `affinity`, one at a time. This script only works out that name. It runs on
# std/bash, which has no sed, awk or git.
set -euo pipefail

refuse() {
  local res=/tmp/linux-rust-refused
  mkdir -p "$res"
  printf 'caos-tools/linux-rust: %s\n' "$1" > "$res/stdout"
  printf 'refused\n' > "$res/failed"
  caos put "$res" /cas/out
  exit 0
}

if [ ! -e /cas/args/root ] && [ ! -L /cas/args/root ]; then
  refuse "needs 'root', an imported source-tree layer (sources/<repo>/<layer>)"
fi
if [ ! -e /cas/args/cmd ]; then refuse "missing the required 'cmd' argument"; fi
caos get /cas/args/cmd
cmd="$(cat /cas/args/cmd)"

# The repository's name here is that of its first own crate in Cargo.lock: a package
# without a `source` line. It stays the same while versions and dependencies change.
caos resolve "$(caos hash /cas/args/root)" "" /cas/tree
if [ "$(caos kind /cas/tree)" != tree ]; then refuse "root must be a source-tree layer (sources/<repo>/<layer>)"; fi
caos get /cas/tree
repo=no-lockfile
if [ -f /cas/tree/Cargo.lock ]; then
  caos get /cas/tree/Cargo.lock
  name=
  while IFS= read -r line; do
    case "$line" in
      '[[package]]')
        if [ -n "$name" ]; then break; fi ;;
      'name = '*)
        name="${line#name = \"}"
        name="${name%\"}" ;;
      'source = '*) name= ;;
    esac
  done < /cas/tree/Cargo.lock
  if [ -n "$name" ]; then repo="$name"; fi
fi

# clippy and check share no build output with build and test, so a builder of their own
# costs no extra compiling, and a clippy need not wait for a long test.
lane=build
if [[ "$cmd" =~ cargo[[:space:]]+(\+[^[:space:]]+[[:space:]]+)?(clippy|check|fmt) ]] &&
  ! [[ "$cmd" =~ cargo[[:space:]]+(\+[^[:space:]]+[[:space:]]+)?(build|test|run|nextest) ]]; then
  lane=check
fi

forward=()
for arg in cwd request-id; do
  if [ -e "/cas/args/$arg" ]; then forward+=("--$arg:@=/cas/args/$arg"); fi
done
# The builder's hash is part of the name, so that a new version of this tool starts a
# builder of its own instead of going to one that still runs the old builder.py.
version="$(caos hash /cas/args/builder)"
request="$(caos prepare-request --base:@=/cas/args/builder "--affinity=$repo/$lane/${version:0:12}" \
  --root:@=/cas/args/root --cmd:@=/cas/args/cmd "${forward[@]}")"
caos run-request-then "$request"
