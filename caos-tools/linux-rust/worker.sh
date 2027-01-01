#!/usr/bin/env bash
# caos-tools/linux-rust: sends the call to a builder of its repository.
#
# A builder (builder.py) is a resident worker: its container stays after a call, with
# the crates and target/ in it, and the server hands it every later call that has the
# same `affinity`, one at a time. This script only works out that name. It runs on
# std/bash, which has no sed, awk or git.
#
# A repository has two queues, and each at most three builders. The second one costs a
# place on the machines and starts with an empty target/, so a call waits up to
# SECOND_AFTER seconds for the first, or COLD_AFTER while the first itself builds from an
# empty target/: what it has built so far saves this call more than the wait costs. Only if
# that build began less than YOUNG seconds before this call, and the second builder has no
# call, it waits YOUNG_AFTER, enough for a short command to end: the second builder would
# be done about as early. The
# wait is a continuation (`caos ref-then`): this script ends, and runs again when the
# queue has changed or the time is over.
#
# A third builder is for bursts only: it opens when both others are busy and two calls of
# the queue, this one included, waited SECOND_AFTER seconds or more in the last WARM
# seconds. Once open and free, it takes calls as a warm second builder does.
# When all eligible builders are busy, calls wait on the shared queue ref, not
# in a selected resident's mailbox. Completion lets each retry for any free
# builder; compare-and-swap reserves it before dispatch. Queue API errors are
# explicit refusals instead of an unreserved dispatch to the first builder.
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
  local res=/tmp/linux-rust-refused
  mkdir -p "$res"
  printf 'caos-tools/linux-rust: %s\n' "$1" > "$res/stdout"
  printf 'refused\n' > "$res/failed"
  caos put "$res" /cas/out
  exit 0
}

# Where the queue's calls are: a ref whose commit message has these lines, for builders
# 1 to 3, in the calls' order:
#   claim <builder> <id> <time>                        sent there, not started
#   runs <builder> <id> <start> <last sign> cold|warm  renewed every minute
#   ended <builder> <time>                             its last call
#   freed <builder> <time>                             a builder exited cleanly
#   waited <time>                                      a call was sent after a long wait
#   waiter <id> <sent> <seen>                          a waiting call, ordered by <sent>
# worker.sh writes claim, waited and waiter; builder.py the others. They only choose the
# builder: a wrong or missing line costs time, and never runs two calls in one checkout.
CALL_STALE=1800  # a claim whose call was perhaps cancelled
SIGN_STALE=180   # a builder that died in a call
WAITER_REFRESH=120
WAITER_STALE=300
WAITER_GRACE=15
DEFAULT_TIMEOUT=1500
MAX_WAIT=900

read_timeout() {
  limit=$DEFAULT_TIMEOUT
  if [ -e /cas/args/timeout ]; then
    caos get /cas/args/timeout
    limit="$(cat /cas/args/timeout)"
    if ! [[ "$limit" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$limit" -gt 1500 ]; then
      refuse "timeout must be a whole number of seconds from 1 to 1500 (got '$limit')"
    fi
  fi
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
  mapfile -t lines < <(grep -E '^(claim|runs|ended|freed|waited|waiter) ' <<< "$object")
}

write_queue() { # <line>...; fails if another call was faster
  local empty=/tmp/linux-rust-empty commit=/tmp/linux-rust-commit tree new
  : > "$empty"
  tree="$(ask put-object tree "$empty")" || return 1
  {
    printf 'tree %s\n' "$tree"
    printf '%s linux-rust <linux-rust@caos> '"$EPOCHSECONDS"' +0000\n' author committer
    printf '\nlinux-rust queue\n\n'
    printf '%s\n' "$@"
  } > "$commit"
  new="$(ask put-object commit "$commit")" || return 1
  ask ref-set "$queue" "--new=$new" "--expected=$head" || return 1
  head="$new"
}

# Sets builder to 1, 2 or 3, or to nothing if the call should wait until `patience` seconds
# after it was sent. Sets kept to the lines that still count, and my_seen to this call's
# last waiter heartbeat if any.
choose() {
  local line kind which lid time sign state now=$EPOCHSECONDS late='' waits=0 last_waited=0
  local count=(0 0 0 0) first=(0 0 0 0) ended=(0 0 0 0) freed=(0 0 0 0) expired=(0 0 0 0)
  local runs=("" "" "" "") waiters=() waiter_sents=() waiter_seens=()
  kept=()
  my_seen=
  for line in "${lines[@]}"; do
    read -r kind which lid time sign state <<< "$line"
    if [ "$kind" = ended ]; then
      ended[which]=$lid
      kept+=("$line")
    elif [ "$kind" = freed ]; then
      if [ $((now - lid)) -lt "$WARM" ]; then
        if [ "$lid" -gt "${freed[which]}" ]; then freed[which]=$lid; fi
        kept+=("$line")
      fi
    elif [ "$kind" = runs ]; then
      if [ $((now - sign)) -lt "$SIGN_STALE" ]; then
        runs[which]=$state
        count[which]=1
        first[which]=$time
        kept+=("$line")
      elif [ $((sign + SIGN_STALE)) -gt "${expired[which]}" ]; then
        expired[which]=$((sign + SIGN_STALE))
      fi
    elif [ "$kind" = waited ]; then
      if [ $((now - which)) -lt "$WARM" ]; then
        waits=$((waits + 1))
        if [ "$which" -gt "$last_waited" ]; then last_waited=$which; fi
        kept+=("$line")
      fi
    elif [ "$kind" = waiter ]; then
      if [ $((now - time)) -lt "$WAITER_STALE" ]; then
        if [ "$which" = "${id:-}" ]; then
          my_seen=$time
        else
          waiters+=("$which")
          waiter_sents+=("$lid")
          waiter_seens+=("$time")
          kept+=("$line")
        fi
      fi
    fi
  done
  for line in "${lines[@]}"; do
    read -r kind which lid time <<< "$line"
    if [ "$kind" != claim ]; then continue; fi
    if [ $((now - time)) -ge "$CALL_STALE" ]; then
      if [ $((time + CALL_STALE)) -gt "${expired[which]}" ]; then
        expired[which]=$((time + CALL_STALE))
      fi
      continue
    fi
    if [ -z "${runs[which]}" ]; then
      # A builder starts its next call within seconds, so this one was cancelled.
      if [ "${ended[which]}" -ge "$time" ] && [ $((now - ended[which])) -ge 30 ]; then
        if [ $((ended[which] + 30)) -gt "${expired[which]}" ]; then
          expired[which]=$((ended[which] + 30))
        fi
        continue
      fi
      # An unstarted claim may still be waiting for capacity. Keep it reserved
      # until CALL_STALE rather than sending more calls to that same owner.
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
  # This call counts too. Those that still wait elsewhere have left no line yet.
  if [ $((now - sent)) -ge "$SECOND_AFTER" ]; then waits=$((waits + 1)); fi
  builder=
  if [ "${count[1]}" = 0 ]; then
    builder=1
    # Both are free: the one that is more likely to be there still. After an idle hour the
    # server ends both.
    if [ "${count[2]}" = 0 ] && [ "${ended[2]}" -gt "${ended[1]}" ] &&
      [ $((now - ended[2])) -lt 3600 ]; then
      builder=2
    fi
    if [ "${count[3]}" = 0 ] && [ "${ended[3]}" -gt "${ended[builder]}" ] &&
      [ $((now - ended[3])) -lt "$WARM" ]; then
      builder=3
    fi
  elif [ "${count[2]}" = 0 ] && [ $((now - ended[2])) -lt "$WARM" ]; then
    builder=2
  elif [ "${count[3]}" = 0 ] && [ $((now - ended[3])) -lt "$WARM" ]; then
    builder=3
  elif [ "${count[2]}" = 0 ] && [ -n "$late" ]; then
    builder=2
  elif [ "${count[2]}" != 0 ] && [ "${count[3]}" = 0 ] && [ "$waits" -ge 2 ]; then
    builder=3
  elif [ -n "$late" ]; then
    # Do not commit a call to a busy owner's mailbox: it cannot move when another
    # builder becomes free. Keep waiting on the shared ref instead, and choose
    # again on completion (or after a minute if a notification was lost).
    patience=$((now - sent + SECOND_AFTER))
  fi

  if [ -n "$builder" ] && [ "${#waiters[@]}" -gt 0 ]; then
    local i older=0 head_sent=0 head_seen=0
    for i in "${!waiters[@]}"; do
      if [ "$head_sent" = 0 ] || [ "${waiter_sents[i]}" -lt "$head_sent" ]; then
        head_sent=${waiter_sents[i]}
        head_seen=${waiter_seens[i]}
      fi
      if [ "${waiter_sents[i]}" -lt "$sent" ] ||
        { [ "${waiter_sents[i]}" -eq "$sent" ] && [[ "${waiters[i]}" < "${id:-}" ]]; }; then
        older=$((older + 1))
      fi
    done
    if [ "$older" -gt 0 ]; then
      local free_since=${ended[builder]}
      if [ "${freed[builder]}" -gt "$free_since" ]; then free_since=${freed[builder]}; fi
      if [ "${expired[builder]}" -gt "$free_since" ]; then free_since=${expired[builder]}; fi
      if [ "$free_since" = 0 ]; then
        if [ "$builder" = 1 ]; then
          free_since=${head_seen:-$head_sent}
        elif [ "$builder" = 2 ]; then
          local head_patience=$SECOND_AFTER
          if [ "${runs[1]}" = cold ] || { [ -z "${runs[1]}" ] && [ $((first[1] - ended[1])) -ge "$WARM" ]; }; then
            head_patience=$COLD_AFTER
            if [ "${count[2]}" = 0 ] && [ $((head_sent - first[1])) -lt "$YOUNG" ]; then head_patience=$YOUNG_AFTER; fi
          fi
          free_since=$((head_sent + head_patience))
        else
          free_since=$((head_sent + SECOND_AFTER))
          if [ "$last_waited" -gt "$free_since" ]; then free_since=$last_waited; fi
        fi
      fi
      local yield_until=$((free_since + older * WAITER_GRACE))
      if [ "$now" -lt "$yield_until" ]; then
        builder=
        patience=$((yield_until - sent))
      fi
    fi
  fi
}

# Sends the call only after reserving a free builder, or waits without holding
# a resident checkout. A broken queue must not silently funnel calls into builder 1.
send() { # <queue's name>
  local version affinity request forward=() arg id left again line add reserved=''
  local limit="${limit:-$DEFAULT_TIMEOUT}" wait_budget wait_deadline call_deadline remaining wait_left
  local deadline_msg=''
  if ! [[ "$limit" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$limit" -gt 1500 ]; then limit=$DEFAULT_TIMEOUT; fi
  wait_budget=$limit
  if [ "$wait_budget" -gt "$MAX_WAIT" ]; then wait_budget=$MAX_WAIT; fi
  wait_deadline=$((sent + wait_budget))
  call_deadline=$((sent + limit))
  # The builder's hash is part of the name, so that a new version of this tool starts a
  # builder of its own instead of going to one that still runs the old builder.py.
  version="$(caos hash /cas/args/builder)"
  affinity="$1/${version:0:12}"
  queue="$(printf %s "$affinity" | sha1sum)"
  queue="refs/caos/linux-rust/${queue%% *}"
  id="${call_id:-$sent-$RANDOM$RANDOM$RANDOM}"
  reads=0
  builder=1
  for _ in {1..16}; do
    if ! read_queue; then refuse "cannot read the builder queue; nothing was dispatched; retry this call"; fi
    # A claim that was written although its answer got lost.
    for line in "${lines[@]}"; do
      if [[ "$line" =~ ^claim\ ([123])\ "$id"\  ]]; then
        builder="${BASH_REMATCH[1]}"
        reserved=yes
        break 2
      fi
    done
    choose
    if [ -z "$builder" ]; then
      if [ "$EPOCHSECONDS" -ge "$wait_deadline" ]; then
        if [ -n "$my_seen" ]; then
          if ! write_queue "${kept[@]}"; then
            sleep "0.$((RANDOM % 5 + 1))"
            continue
          fi
        fi
        deadline_msg="all builders for $1 are busy; waited $((EPOCHSECONDS - sent))s without a free builder (timeout ${limit}s); nothing ran; retry later"
        break
      fi
      if [ $((wait_deadline - EPOCHSECONDS)) -gt 1 ] &&
        { [ -z "$my_seen" ] || [ $((EPOCHSECONDS - my_seen)) -ge "$WAITER_REFRESH" ]; }; then
        if ! write_queue "${kept[@]}" "waiter $id $sent $EPOCHSECONDS"; then
          sleep "0.$((RANDOM % 5 + 1))"
          continue
        fi
        my_seen=$EPOCHSECONDS
        if [ "$EPOCHSECONDS" -ge "$wait_deadline" ]; then
          continue
        fi
      fi
      break
    fi
    remaining=$((call_deadline - EPOCHSECONDS))
    if [ "$remaining" -lt 1 ]; then
      if [ -n "$my_seen" ]; then
        if ! write_queue "${kept[@]}"; then
          sleep "0.$((RANDOM % 5 + 1))"
          continue
        fi
      fi
      builder=
      deadline_msg="call timed out before starting ($((EPOCHSECONDS - sent))s elapsed, timeout ${limit}s); nothing ran; retry later"
      break
    fi
    add=()
    if [ $((EPOCHSECONDS - sent)) -ge "$SECOND_AFTER" ]; then add+=("waited $EPOCHSECONDS"); fi
    add+=("claim $builder $id $EPOCHSECONDS")
    if write_queue "${kept[@]}" "${add[@]}"; then reserved=yes; break; fi
    sleep "0.$((RANDOM % 5 + 1))"
  done
  if [ -n "$deadline_msg" ]; then refuse "$deadline_msg"; fi
  if [ -z "$builder" ]; then
    if [ "$EPOCHSECONDS" -ge "$wait_deadline" ]; then
      refuse "all builders for $1 are busy; waited $((EPOCHSECONDS - sent))s without a free builder (timeout ${limit}s); nothing ran; retry later"
    fi
    left=$((sent + patience - EPOCHSECONDS))
    if [ "$patience" -gt 0 ] && [ "$left" -gt "$patience" ]; then left=$patience; fi
    if [ "$left" -gt "$WAITER_REFRESH" ]; then left=$WAITER_REFRESH; fi
    wait_left=$((wait_deadline - EPOCHSECONDS))
    if [ "$left" -gt "$wait_left" ]; then left=$wait_left; fi
    if [ "$left" -lt 1 ]; then left=1; fi
    # The first run's own arguments every time, so that they don't pile up. The round
    # makes each run's arguments new: the server takes equal ones for a loop.
    first_args="${first_args:-$(caos hash /cas/args)}"
    if again="$(caos curry "--base:hash=$first_args" "--first-args=$first_args" "--queue=$1" \
      "--sent=$sent" "--id=$id" "--round=$((${round:-0} + 1))")" &&
      caos ref-then "$queue" "--expected=$head" "--timeout=$left" "--then:hash=$again" --catch; then
      exit 0
    fi
    refuse "cannot wait for the builder queue; nothing was dispatched; retry this call"
  fi
  if [ -z "$reserved" ]; then refuse "cannot reserve a builder; nothing was dispatched; retry this call"; fi
  if [ "$builder" != 1 ]; then affinity+="/$builder"; fi
  # The reservation is committed before dispatch; other callers can wait for it.
  forward=("--queue=$queue" "--claim=$builder $id")
  for arg in cwd request-id; do
    if [ -e "/cas/args/$arg" ]; then forward+=("--$arg:@=/cas/args/$arg"); fi
  done
  remaining=$((call_deadline - EPOCHSECONDS))
  if [ "$remaining" -gt "$limit" ]; then remaining=$limit; fi
  if [ "$remaining" -lt 1 ]; then remaining=1; fi
  if [ -e /cas/args/timeout ] || [ "$remaining" -lt "$limit" ]; then
    if [ "$remaining" -eq "$limit" ] && [ -e /cas/args/timeout ]; then
      forward+=("--timeout:@=/cas/args/timeout")
    else
      forward+=("--timeout=$remaining")
    fi
  fi
  request="$(caos prepare-request --base:@=/cas/args/builder "--affinity=$affinity" \
    "--sent=$sent" --root:@=/cas/args/root --cmd:@=/cas/args/cmd "${forward[@]}")"
  caos run-request-then "$request"
  exit 0
}

round=0
if [ -e /cas/args/first-args ]; then
  for arg in first-args queue sent round; do caos get "/cas/args/$arg"; done
  read_timeout
  first_args="$(cat /cas/args/first-args)"
  sent="$(cat /cas/args/sent)"
  round="$(cat /cas/args/round)"
  if [ -e /cas/args/id ]; then
    caos get /cas/args/id
    call_id="$(cat /cas/args/id)"
  fi
  send "$(cat /cas/args/queue)"
fi

if [ ! -e /cas/args/root ] && [ ! -L /cas/args/root ]; then
  refuse "needs 'root', an imported source-tree layer (sources/<repo>/<layer>)"
fi
if [ ! -e /cas/args/cmd ]; then refuse "missing the required 'cmd' argument"; fi
caos get /cas/args/cmd
cmd="$(cat /cas/args/cmd)"
read_timeout

caos resolve "$(caos hash /cas/args/root)" "" /cas/tree
if [ "$(caos kind /cas/tree)" != tree ]; then refuse "root must be a source-tree layer (sources/<repo>/<layer>)"; fi
caos get /cas/tree
export LC_ALL=C
shopt -s nullglob

# An imported layer inside the tree is there only as a file with its raw commit, and
# builder.py would save it as that file: the layer would be gone from the session. So a
# root above layers is refused: `.`, `sources` or `sources/<repo>`, which have them one to
# three levels down. A layer itself is a commit and isn't searched.
if [ "$(caos kind /cas/args/root)" != commit ]; then
  found=/tmp/linux-rust-layers
  : > "$found"
  folders=(/cas/tree)
  for depth in 1 2 3; do
    files=()
    below=()
    for folder in "${folders[@]}"; do
      for path in "$folder"/*; do
        if [ -L "$path" ]; then continue; fi
        if [ -d "$path" ]; then below+=("$path"); else files+=("$path"); fi
      done
    done
    if [ "${#files[@]}" != 0 ]; then
      # shellcheck disable=SC2016
      printf '%s\0' "${files[@]}" | xargs -0 -n 32 -P 16 bash -euc '
        for path; do
          kind="$(caos kind "$path")"
          if [ "$kind" = commit ]; then printf "%s\n" "${path#/cas/tree/}"; fi
        done' _ >> "$found"
    fi
    if [ "$depth" = 3 ] || [ "${#below[@]}" = 0 ]; then break; fi
    folders=("${below[@]}")
    printf '%s\0' "${folders[@]}" | xargs -0 -n 1 -P 16 caos get
  done
  mapfile -t layers < <(sort "$found")
  if [ "${#layers[@]}" != 0 ]; then
    more=
    if [ "${#layers[@]}" -gt 5 ]; then more=" and $((${#layers[@]} - 5)) more"; fi
    names="$(printf ', %s' "${layers[@]:0:5}")"
    refuse "root contains imported layers (${names#, }$more), and saving the result would turn them into plain files. Nothing was run or changed. Name one layer as root: sources/<repo>/<layer>. If the command needs files of another repository too, copy them into a scratch layer with caos-std/copy first"
  fi
fi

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
# there too: one that hangs would hold up every build. They get no queue of their own,
# because each builder takes a place on the machines.
lane=build
if [[ "${cmd,,}" =~ playwright|puppeteer|chromium ]]; then
  lane=check
elif [[ "$cmd" =~ cargo[[:space:]]+(\+[^[:space:]]+[[:space:]]+)?(clippy|check|fmt) ]] &&
  ! [[ "$cmd" =~ cargo[[:space:]]+(\+[^[:space:]]+[[:space:]]+)?(build|test|run|nextest) ]]; then
  lane=check
fi

send "$repo/$lane"
