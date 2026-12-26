#!/usr/bin/env bash
# caos-tools/linux-rust: sends the call to a builder of its repository.
#
# A builder (builder.py) is a resident worker: its container stays after a call, with
# the crates and target/ in it, and the server hands it every later call that has the
# same `affinity`, one at a time. This script only works out that name. It runs on
# std/bash, which has no sed, awk or git.
#
# A repository has two queues, and each at most two builders. The second one costs a
# place on the machines and starts with an empty target/, so a call waits up to
# SECOND_AFTER seconds for the first, or COLD_AFTER while the first itself builds from an
# empty target/: a second full build beside it would slow both down, and would rarely
# end earlier than the first one's plus a warm build. That wait is a continuation (`caos ref-then`): this
# script ends, and runs again when the queue has changed or the time is over.
set -euo pipefail
sent=$EPOCHSECONDS
SECOND_AFTER=60
COLD_AFTER=300
# So long after its last call a builder counts as warm. The server takes its place away
# earlier only when jobs wait for one (CAOS_RESIDENT_IDLE_SECS in env/flake.nix).
WARM=900
# A call lasts at most 1500 s, plus fetching and saving. An older claim was left by a
# call that was cancelled or whose builder died.
STALE=1800

refuse() {
  local res=/tmp/linux-rust-refused
  mkdir -p "$res"
  printf 'caos-tools/linux-rust: %s\n' "$1" > "$res/stdout"
  printf 'refused\n' > "$res/failed"
  caos put "$res" /cas/out
  exit 0
}

# Where the queue's claims are: a ref whose commit message has a line `claim <builder>
# <id> <time>` for each call under way or waiting, in their order, and `ended <builder>
# <time>` for a builder's last call. builder.py removes the claims. They only choose the
# builder: a wrong or missing one costs time, and never runs two calls in one checkout.
read_queue() { # sets lines and head; fails if the server doesn't answer
  local at="/cas/queue-$((++reads))" code=0 object
  lines=()
  head=absent
  caos ref-get "$queue" "$at" || code=$?
  if [ "$code" = 2 ]; then return 0; fi
  if [ "$code" != 0 ]; then return 1; fi
  head="$(caos hash "$at")" || return 1
  object="$(caos cat-object "$head")" || return 1
  mapfile -t lines < <(grep -E '^(claim|ended) ' <<< "$object")
}

write_queue() { # <line>...; fails if another call was faster
  local empty=/tmp/linux-rust-empty commit=/tmp/linux-rust-commit tree new
  : > "$empty"
  tree="$(caos put-object tree "$empty")" || return 1
  {
    printf 'tree %s\n' "$tree"
    printf '%s linux-rust <linux-rust@caos> '"$EPOCHSECONDS"' +0000\n' author committer
    printf '\nlinux-rust queue\n\n'
    printf '%s\n' "$@"
  } > "$commit"
  new="$(caos put-object commit "$commit")" || return 1
  caos ref-set "$queue" "--new=$new" "--expected=$head"
}

# Sets builder to 1 or 2, or to nothing if the call should wait until `patience` seconds
# after it was sent.
choose() {
  local kind which id time now=$EPOCHSECONDS late=
  local count=(0 0 0) first=(0 0 0) ended=(0 0 0) warm=("" "" "")
  kept=()
  for line in "${lines[@]}"; do
    read -r kind which id time <<< "$line"
    if [ "$kind" = ended ]; then
      kept+=("$line")
      ended[which]=$id
      if [ $((now - id)) -lt "$WARM" ]; then warm[which]=yes; fi
    elif [ $((now - time)) -lt "$STALE" ]; then
      kept+=("$line")
      if [ "${count[which]}" = 0 ]; then first[which]=$time; fi
      count[which]=$((count[which] + 1))
    fi
  done
  # builder.py sets a claim's time anew when its call starts.
  patience=$SECOND_AFTER
  if [ $((first[1] - ended[1])) -ge "$WARM" ]; then patience=$COLD_AFTER; fi
  if [ $((now - sent)) -ge "$patience" ]; then late=yes; fi
  builder=
  if [ "${count[1]}" = 0 ] && { [ -n "${warm[1]}" ] || [ "${count[2]}" != 0 ] || [ -z "${warm[2]}" ]; }; then
    builder=1
  elif [ "${count[2]}" = 0 ] && { [ -n "${warm[2]}" ] || [ -n "$late" ]; }; then
    builder=2
  elif [ -n "$late" ]; then
    # Both are busy: the shorter queue, or the one whose first call has run longer.
    builder=1
    if [ "${count[2]}" -lt "${count[1]}" ] ||
      { [ "${count[2]}" = "${count[1]}" ] && [ "${first[2]}" -lt "${first[1]}" ]; }; then
      builder=2
    fi
  fi
}

# Sends the call to a builder, or waits. Without an answer about the queue the call goes
# to the first builder, as if there were no second.
send() { # <queue's name>
  local version affinity request forward=() arg claim="" id left again
  # The builder's hash is part of the name, so that a new version of this tool starts a
  # builder of its own instead of going to one that still runs the old builder.py.
  version="$(caos hash /cas/args/builder)"
  affinity="$1/${version:0:12}"
  queue="$(printf %s "$affinity" | sha1sum)"
  queue="refs/caos/linux-rust/${queue%% *}"
  id="$sent-$RANDOM$RANDOM$RANDOM"
  reads=0
  builder=1
  for _ in 1 2 3 4 5 6 7 8; do
    if ! read_queue; then builder=1; break; fi
    choose
    if [ -z "$builder" ]; then
      left=$((sent + patience - EPOCHSECONDS))
      if [ "$left" -lt 1 ]; then left=1; fi
      if [ "$left" -gt "$patience" ]; then left=$patience; fi
      # The first run's own arguments every time, so that they don't pile up.
      first_args="${first_args:-$(caos hash /cas/args)}"
      again="$(caos curry "--base:hash=$first_args" "--first-args=$first_args" "--queue=$1" "--sent=$sent")"
      caos ref-then "$queue" "--expected=$head" "--timeout=$left" "--then:hash=$again" --catch
      exit 0
    fi
    if write_queue "${kept[@]}" "claim $builder $id $EPOCHSECONDS"; then
      claim="$builder $id"
      break
    fi
    builder=1
    sleep "0.$((RANDOM % 5 + 1))"
  done
  if [ "$builder" = 2 ]; then affinity+=/2; fi
  if [ -n "$claim" ]; then forward+=("--queue=$queue" "--claim=$claim"); fi
  for arg in cwd timeout request-id; do
    if [ -e "/cas/args/$arg" ]; then forward+=("--$arg:@=/cas/args/$arg"); fi
  done
  request="$(caos prepare-request --base:@=/cas/args/builder "--affinity=$affinity" \
    "--sent=$sent" --root:@=/cas/args/root --cmd:@=/cas/args/cmd "${forward[@]}")"
  caos run-request-then "$request"
  exit 0
}

if [ -e /cas/args/first-args ]; then
  caos get /cas/args/first-args
  caos get /cas/args/queue
  caos get /cas/args/sent
  first_args="$(cat /cas/args/first-args)"
  sent="$(cat /cas/args/sent)"
  send "$(cat /cas/args/queue)"
fi

if [ ! -e /cas/args/root ] && [ ! -L /cas/args/root ]; then
  refuse "needs 'root', an imported source-tree layer (sources/<repo>/<layer>)"
fi
if [ ! -e /cas/args/cmd ]; then refuse "missing the required 'cmd' argument"; fi
caos get /cas/args/cmd
cmd="$(cat /cas/args/cmd)"
if [ -e /cas/args/timeout ]; then
  caos get /cas/args/timeout
  limit="$(cat /cas/args/timeout)"
  if ! [[ "$limit" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$limit" -gt 1500 ]; then
    refuse "timeout must be a whole number of seconds from 1 to 1500 (got '$limit')"
  fi
fi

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

send "$repo/$lane"
