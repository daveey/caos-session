#!/usr/bin/env bash
# caos-tools/linux-swift: sends the call to a builder of its repository.
#
# A builder (builder.py) is a resident worker: its container stays after a call, with
# SwiftPM's cache and .build/ in it, and the server hands it every later call that has the
# same `affinity`, one at a time. This script only works out that name. It runs on
# std/bash, which has no sed, awk or git. The queue is that of caos-tools/linux-rust.
#
# A repository has one queue and at most two builders. The second one costs a place on the
# machines and starts with an empty .build/, so a call waits up to SECOND_AFTER seconds for
# the first, or COLD_AFTER while the first itself builds from an empty .build/: what it has
# built so far saves this call more than the wait costs. Only if that build began less than
# YOUNG seconds before this call, and the second builder has no call, it waits YOUNG_AFTER,
# enough for a short command to end: the second builder would be done about as early. The
# wait is a continuation (`caos ref-then`): this script ends, and runs again when the
# queue has changed or the time is over.
set -euo pipefail
sent=$EPOCHSECONDS
SECOND_AFTER=60
COLD_AFTER=300
YOUNG=60
YOUNG_AFTER=20
# A builder that ended a call this long ago still has its place: CAOS_RESIDENT_IDLE_SECS in
# env/flake.nix. After that a job that finds no place may take it.
WARM=900

refuse() {
  local res=/tmp/linux-swift-refused
  mkdir -p "$res"
  printf 'caos-tools/linux-swift: %s\n' "$1" > "$res/stdout"
  printf 'refused\n' > "$res/failed"
  caos put "$res" /cas/out
  exit 0
}

# Where the queue's calls are: a ref whose commit message has these lines, for builder 1
# and 2, in the calls' order:
#   claim <builder> <id> <time>                        sent there, not started
#   runs <builder> <id> <start> <last sign> cold|warm  renewed every minute
#   ended <builder> <time>                             its last call
# worker.sh writes the first, builder.py the others. They only choose the builder: a wrong
# or missing line costs time, and never runs two calls in one checkout.
CALL_STALE=1800 # a claim whose call was perhaps cancelled
SIGN_STALE=180  # a builder that died in a call

ask() { timeout 10 caos "$@"; }

read_queue() { # sets lines and head; fails if the server doesn't answer
  local at="/cas/queue-$((++reads))" code=0 object
  lines=()
  head=absent
  ask ref-get "$queue" "$at" || code=$?
  if [ "$code" = 2 ]; then return 0; fi
  if [ "$code" != 0 ]; then return 1; fi
  head="$(ask hash "$at")" || return 1
  object="$(ask cat-object "$head")" || return 1
  mapfile -t lines < <(grep -E '^(claim|runs|ended) ' <<< "$object")
}

write_queue() { # <line>...; fails if another call was faster
  local empty=/tmp/linux-swift-empty commit=/tmp/linux-swift-commit tree new
  : > "$empty"
  tree="$(ask put-object tree "$empty")" || return 1
  {
    printf 'tree %s\n' "$tree"
    printf '%s linux-swift <linux-swift@caos> '"$EPOCHSECONDS"' +0000\n' author committer
    printf '\nlinux-swift queue\n\n'
    printf '%s\n' "$@"
  } > "$commit"
  new="$(ask put-object commit "$commit")" || return 1
  ask ref-set "$queue" "--new=$new" "--expected=$head"
}

# Sets builder to 1 or 2, or to nothing if the call should wait until `patience` seconds
# after it was sent. Sets kept to the lines that still count.
choose() {
  local line kind which id time sign state now=$EPOCHSECONDS late='' stuck=''
  local count=(0 0 0) first=(0 0 0) ended=(0 0 0) runs=("" "" "")
  kept=()
  for line in "${lines[@]}"; do
    read -r kind which id time sign state <<< "$line"
    if [ "$kind" = ended ]; then
      ended[which]=$id
      kept+=("$line")
    elif [ "$kind" = runs ] && [ $((now - sign)) -lt "$SIGN_STALE" ]; then
      runs[which]=$state
      count[which]=1
      first[which]=$time
      kept+=("$line")
    fi
  done
  for line in "${lines[@]}"; do
    read -r kind which id time <<< "$line"
    if [ "$kind" != claim ] || [ $((now - time)) -ge "$CALL_STALE" ]; then continue; fi
    if [ -z "${runs[which]}" ]; then
      # A builder starts its next call within seconds, so this one was cancelled.
      if [ "${ended[which]}" -ge "$time" ] && [ $((now - ended[which])) -ge 30 ]; then continue; fi
      # It finds no place, or was cancelled before. At the first builder others may queue
      # behind it, as they always did. The second one is no way out then.
      if [ "${ended[which]}" -lt "$time" ] && [ $((now - time)) -ge 120 ]; then
        if [ "$which" = 1 ]; then continue; fi
        stuck=yes
      fi
    fi
    if [ "${count[which]}" = 0 ]; then first[which]=$time; fi
    count[which]=$((count[which] + 1))
    kept+=("$line")
  done

  patience=$SECOND_AFTER
  if [ "${runs[1]}" = cold ] || { [ -z "${runs[1]}" ] && [ $((first[1] - ended[1])) -ge "$WARM" ]; }; then
    patience=$COLD_AFTER
    if [ "${count[2]}" = 0 ] && [ $((sent - first[1])) -lt "$YOUNG" ]; then patience=$YOUNG_AFTER; fi
  fi
  if [ $((now - sent)) -ge "$patience" ]; then late=yes; fi
  builder=
  if [ "${count[1]}" = 0 ]; then
    builder=1
    # Both are free: the one that is more likely to be there still. After an idle hour the
    # server ends both.
    if [ "${count[2]}" = 0 ] && [ "${ended[2]}" -gt "${ended[1]}" ] &&
      [ $((now - ended[2])) -lt 3600 ]; then
      builder=2
    fi
  elif [ "${count[2]}" = 0 ] && { [ $((now - ended[2])) -lt "$WARM" ] || [ -n "$late" ]; }; then
    builder=2
  elif [ -n "$late" ]; then
    # Both are busy: the shorter queue, or the one whose first call has run longer.
    builder=1
    if [ -z "$stuck" ] && { [ "${count[2]}" -lt "${count[1]}" ] ||
      { [ "${count[2]}" = "${count[1]}" ] && [ "${first[2]}" -lt "${first[1]}" ]; }; }; then
      builder=2
    fi
  fi
}

# Sends the call to a builder, or waits. Without an answer about the queue the call goes
# to the first builder, as if there were no second.
send() { # <queue's name>
  local version affinity request forward=() arg id left again line
  # The builder's hash is part of the name, so that a new version of this tool starts a
  # builder of its own instead of going to one that still runs the old builder.py.
  version="$(caos hash /cas/args/builder)"
  affinity="$1/${version:0:12}"
  queue="$(printf %s "$affinity" | sha1sum)"
  queue="refs/caos/linux-swift/${queue%% *}"
  id="$sent-$RANDOM$RANDOM$RANDOM"
  reads=0
  builder=1
  for _ in 1 2 3 4 5 6 7 8; do
    if ! read_queue; then builder=1; break; fi
    # A claim that was written although its answer got lost.
    for line in "${lines[@]}"; do
      if [[ "$line" = "claim $builder $id "* ]]; then break 2; fi
    done
    choose
    if [ -z "$builder" ]; then
      left=$((sent + patience - EPOCHSECONDS))
      if [ "$left" -lt 1 ]; then left=1; fi
      if [ "$left" -gt "$patience" ]; then left=$patience; fi
      # The first run's own arguments every time, so that they don't pile up. The round
      # makes each run's arguments new: the server takes equal ones for a loop.
      first_args="${first_args:-$(caos hash /cas/args)}"
      if again="$(caos curry "--base:hash=$first_args" "--first-args=$first_args" "--queue=$1" \
        "--sent=$sent" "--round=$((round + 1))")" &&
        caos ref-then "$queue" "--expected=$head" "--timeout=$left" "--then:hash=$again" --catch; then
        exit 0
      fi
      builder=1
      break
    fi
    if write_queue "${kept[@]}" "claim $builder $id $EPOCHSECONDS"; then break; fi
    sleep "0.$((RANDOM % 5 + 1))"
  done
  if [ "$builder" = 2 ]; then affinity+=/2; fi
  # Also if the claim couldn't be written: the builder writes it when the call starts.
  forward=("--queue=$queue" "--claim=$builder $id")
  for arg in cwd timeout request-id; do
    if [ -e "/cas/args/$arg" ]; then forward+=("--$arg:@=/cas/args/$arg"); fi
  done
  request="$(caos prepare-request --base:@=/cas/args/builder "--affinity=$affinity" \
    "--sent=$sent" --root:@=/cas/args/root --cmd:@=/cas/args/cmd "${forward[@]}")"
  caos run-request-then "$request"
  exit 0
}

round=0
if [ -e /cas/args/first-args ]; then
  for arg in first-args queue sent round; do caos get "/cas/args/$arg"; done
  first_args="$(cat /cas/args/first-args)"
  sent="$(cat /cas/args/sent)"
  round="$(cat /cas/args/round)"
  send "$(cat /cas/args/queue)"
fi

if [ ! -e /cas/args/root ] && [ ! -L /cas/args/root ]; then
  refuse "requires a 'root' argument naming an imported source-tree layer (e.g. sources/<repo>/01-<name>)"
fi
kind="$(caos kind /cas/args/root 2>/dev/null || true)"
if [ "$kind" != commit ]; then
  refuse "root must name an imported source-tree commit layer (e.g. sources/<repo>/01-<name>), got kind '$kind'"
fi
if [ ! -e /cas/args/cmd ]; then refuse "missing required 'cmd' argument"; fi
if [ -e /cas/args/timeout ]; then
  caos get /cas/args/timeout
  limit="$(cat /cas/args/timeout)"
  if ! [[ "$limit" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$limit" -gt 1500 ]; then
    refuse "timeout must be a whole number of seconds from 1 to 1500 (got '$limit')"
  fi
fi

caos resolve "$(caos hash /cas/args/root)" "" /cas/tree
if [ "$(caos kind /cas/tree)" != tree ]; then refuse "resolved root is not a directory tree"; fi
caos get /cas/tree

# A call isn't told which repository its tree is from, so the name is that of the package
# in Package.swift: the first `name: "..."` from `Package(` on, whole-line comments aside.
# It stays the same while versions and dependencies change. Prints nothing if there is none.
name_in() {
  local line inside='' pattern='name:[[:space:]]*"([^"]+)"'
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^[[:space:]]*// ]]; then continue; fi
    if [ -z "$inside" ]; then
      if [[ "$line" != *'Package('* ]]; then continue; fi
      inside=yes
      line="${line#*Package(}"
    fi
    if [[ "$line" =~ $pattern ]]; then
      printf %s "${BASH_REMATCH[1]}"
      return
    fi
  done < "$1"
}

# The Package.swift nearest the top counts, and of several in equally deep folders the
# first by path, in byte order; hidden folders don't. The search ends two folders down:
# every folder must be fetched before its files show. The folder's path goes in front of
# the name, so that common package names in two repositories stay apart. A manifest without
# a name to read gets its folder's name.
repo=no-package
export LC_ALL=C
shopt -s nullglob
folders=(/cas/tree)
for depth in 0 1 2; do
  for folder in "${folders[@]}"; do
    if [ ! -f "$folder/Package.swift" ] || [ -L "$folder/Package.swift" ]; then continue; fi
    caos get "$folder/Package.swift"
    name="$(name_in "$folder/Package.swift")"
    repo="${folder#/cas/tree}/${name:-${folder##*/}}"
    repo="${repo#/}"
    break 2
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

send "$repo"
