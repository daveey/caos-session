#!/usr/bin/env bash
# caos-tools/linux-dev: sends the call to one of four slots, or to a container of its own.
#
# A slot is a resident builder (builder.py): its container stays after a call, with the
# download caches of uv, npm and Playwright in it, and the server hands it every later
# call that has the same `affinity`, one at a time. All repositories share the four slots.
# A call goes only to a free slot, so it never waits behind another call: when all four
# are busy, it goes without `affinity`, to a container that ends with it. It runs on
# std/bash, which has no sed, awk or git.
set -euo pipefail

SLOTS=4
# Where the slots' calls are: a ref whose commit message has these lines:
#   claim <slot> <id> <time>       sent there, not started
#   runs <slot> <id> <last sign>   renewed every minute
#   ended <slot> <time>            its last call
# worker.sh writes the first, builder.py the others. They only choose the slot: a wrong
# or missing line costs time, and never runs two calls in one checkout.
CLAIM_STALE=1800 # a claim whose call was perhaps cancelled
SIGN_STALE=180   # a builder that died in a call

refuse() {
  local res=/tmp/linux-dev-refused
  mkdir -p "$res"
  printf '%s\n' "$1" > "$res/stdout"
  printf 'refused\n' > "$res/failed"
  caos put "$res" /cas/out
  exit 0
}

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
  local empty=/tmp/linux-dev-empty commit=/tmp/linux-dev-commit tree new
  : > "$empty"
  tree="$(ask put-object tree "$empty")" || return 1
  {
    printf 'tree %s\n' "$tree"
    printf '%s linux-dev <linux-dev@caos> '"$EPOCHSECONDS"' +0000\n' author committer
    printf '\nlinux-dev queue\n\n'
    printf '%s\n' "$@"
  } > "$commit"
  new="$(ask put-object commit "$commit")" || return 1
  ask ref-set "$queue" "--new=$new" "--expected=$head"
}

# Sets slot to the free one that worked last, whose container and caches are the most
# likely to be there still, or to nothing if all are busy. Sets kept to the lines that
# still count.
choose() {
  local line kind which id time now=$EPOCHSECONDS other
  local busy=() ended=()
  kept=()
  for line in "${lines[@]}"; do
    read -r kind which id time <<< "$line"
    if [ "$kind" = ended ]; then
      ended[which]=$id
    elif [ "$kind" = claim ] && [ $((now - time)) -lt "$CLAIM_STALE" ]; then
      busy[which]=yes
    elif [ "$kind" = runs ] && [ $((now - time)) -lt "$SIGN_STALE" ]; then
      busy[which]=yes
    else
      continue
    fi
    kept+=("$line")
  done
  slot=
  for ((other = 1; other <= SLOTS; other++)); do
    if [ -n "${busy[other]:-}" ]; then continue; fi
    if [ -z "$slot" ] || [ "${ended[other]:-0}" -gt "${ended[slot]:-0}" ]; then slot=$other; fi
  done
}

if [ ! -e /cas/args/root ] && [ ! -L /cas/args/root ]; then
  refuse "caos-tools/linux-dev requires a 'root' argument naming an imported source-tree layer (e.g. sources/<repo>/01-<name>)"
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

# The builder's hash is part of the names, so that a new version of this tool gets slots of
# its own instead of those that still run the old builder.py.
version="$(caos hash /cas/args/builder)"
queue="refs/caos/linux-dev/${version:0:12}"
id="$EPOCHSECONDS-$RANDOM$RANDOM$RANDOM"
reads=0
chosen=
for _ in 1 2 3 4 5 6 7 8; do
  # Without an answer about the queue the call gets a container of its own.
  if ! read_queue; then break; fi
  # A claim that was written although its answer got lost.
  for line in "${lines[@]}"; do
    read -r word which name _ <<< "$line"
    if [ "$word" = claim ] && [ "$name" = "$id" ]; then
      chosen=$which
      break 2
    fi
  done
  choose
  if [ -z "$slot" ]; then break; fi
  if write_queue "${kept[@]}" "claim $slot $id $EPOCHSECONDS"; then
    chosen=$slot
    break
  fi
  sleep "0.$((RANDOM % 5 + 1))"
done

forward=()
if [ -n "$chosen" ]; then
  forward=("--affinity=linux-dev/${version:0:12}/$chosen" "--queue=$queue" "--claim=$chosen $id")
fi
for arg in cwd timeout request-id; do
  if [ -e "/cas/args/$arg" ]; then forward+=("--$arg:@=/cas/args/$arg"); fi
done
request="$(caos prepare-request --base:@=/cas/args/builder \
  --root:@=/cas/args/root --cmd:@=/cas/args/cmd "${forward[@]}")"
caos run-request-then "$request"
