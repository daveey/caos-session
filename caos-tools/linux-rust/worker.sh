#!/usr/bin/env bash
# caos-tools/linux-rust: sends the call to the builder of its repository.
#
# The builder (builder.py) is a resident worker: its container stays after a call, with
# the crates and target/ in it, and the server hands it every later call that has the
# same `affinity`, one at a time. This script only works out that name. It runs on
# std/bash, which has no sed, awk or git.
set -euo pipefail
sent=$EPOCHSECONDS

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

caos resolve "$(caos hash /cas/args/root)" "" /cas/tree
if [ "$(caos kind /cas/tree)" != tree ]; then refuse "root must be a source-tree layer (sources/<repo>/<layer>)"; fi
caos get /cas/tree

# A call isn't told which repository its tree is from, so the name is that of the first
# own crate in Cargo.lock: a package without a `source` line. It stays the same while
# versions and dependencies change. Prints nothing if there is none.
crate_in() {
  local line name=
  while IFS= read -r line; do
    case "$line" in
      '[[package]]')
        if [ -n "$name" ]; then break; fi ;;
      'name = '*)
        name="${line#name = \"}"
        name="${name%\"}" ;;
      'source = '*) name= ;;
    esac
  done < "$1"
  printf %s "$name"
}

# The Cargo.lock nearest the top counts, and of several in equally deep folders the
# first by path, in byte order; hidden folders don't. The search ends two folders down:
# every folder must be fetched before its files show. A name found in a folder has the folder's path in
# front, so that common crate names in two repositories stay apart.
repo=no-lockfile
export LC_ALL=C
shopt -s nullglob
folders=(/cas/tree)
for depth in 0 1 2; do
  for folder in "${folders[@]}"; do
    if [ ! -f "$folder/Cargo.lock" ] || [ -L "$folder/Cargo.lock" ]; then continue; fi
    caos get "$folder/Cargo.lock"
    name="$(crate_in "$folder/Cargo.lock")"
    if [ -n "$name" ]; then
      repo="${folder#/cas/tree}/$name"
      repo="${repo#/}"
      break 2
    fi
  done
  if [ "$depth" = 2 ]; then break; fi
  below=()
  for folder in "${folders[@]}"; do
    for path in "$folder"/*/; do
      path="${path%/}"
      if [ ! -L "$path" ]; then below+=("$path"); fi
    done
  done
  if [ "${#below[@]}" = 0 ]; then break; fi
  folders=("${below[@]}")
  printf '%s\0' "${folders[@]}" | xargs -0 -n 1 -P 16 caos get
done

# clippy and check share no build output with build and test, so a builder of their own
# costs no extra compiling, and a clippy need not wait for a long test. Browser tests go
# there too: one that hangs would hold up every build. No third builder for them, because
# each one takes a place on the machines.
lane=build
if [[ "${cmd,,}" =~ playwright|puppeteer|chromium ]]; then
  lane=check
elif [[ "$cmd" =~ cargo[[:space:]]+(\+[^[:space:]]+[[:space:]]+)?(clippy|check|fmt) ]] &&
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
  "--sent=$sent" --root:@=/cas/args/root --cmd:@=/cas/args/cmd "${forward[@]}")"
caos run-request-then "$request"
