#!/usr/bin/env bash
# Runs linux-dev's worker.sh in its image, as an ordinary user and with a
# stand-in for the caos command.  Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
image="$1"
work="$(mktemp -d)"
worker="$work/worker.sh"
cp "$here/../../caos-tools/linux-dev/worker.sh" "$worker"
mkdir "$work/src"
echo original > "$work/src/file"
echo 'worker:x:1000:1000::/tmp:/bin/bash' > "$work/passwd"

# call <dir> <file with cmd> [timeout]: one call; its arguments and result are in $work/<dir>.
call() {
  local cas="$work/$1"
  mkdir -p "$cas/args/root"
  cp "$2" "$cas/args/cmd"
  if [ -n "${3:-}" ]; then
    echo "$3" > "$cas/args/timeout"
  fi
  chmod a+rx "$work"
  chmod -R a+rwX "$cas"
  docker run --rm --user 1000:1000 --tmpfs /tmp:mode=1777,exec \
    -e PATH=/smoke:/bin -v "$here:/smoke:ro" -v "$worker:/worker.sh:ro" \
    -v "$work/passwd:/etc/passwd:ro" -v "$work/src:/src:ro" -v "$cas:/cas" \
    --entrypoint /bin/bash "$image" /worker.sh
}

call first "$here/cmd"
out="$(cat "$work/first/out/stdout")"
printf '%s\n' "$out"
grep -q '^exit: 0$' <<< "$out"
grep -q '^single programs work$' <<< "$out"
grep -q '^postgres says 42$' <<< "$out"
grep -q '^ready-made node says 42$' <<< "$out"
grep -q '^numpy says 42$' <<< "$out"
grep -q '^blender wrote glTF$' <<< "$out"
grep -q '^ffmpeg wrote mp3$' <<< "$out"
grep -q '^headless browser says 42$' <<< "$out"
grep -q '^window browser says 42$' <<< "$out"
grep -q 'own browser says 42' <<< "$out"
grep -q '^downloaded browser says 42$' <<< "$out"
grep -Eq '^timing: fetch [0-9.]+s, copy [0-9.]+s, command [0-9.]+s, clean [0-9.]+s, save [0-9.]+s$' <<< "$out"
[ "$(cat "$work/first/newtree/file")" = changed ]

# A limit of the call's own.
echo 'sleep 60' > "$work/sleep"
call short "$work/sleep" 2
grep -q '^exit: 124$' "$work/short/out/stdout"
grep -q 'timed out after 2s' "$work/short/out/stdout"
call long "$work/sleep" 1501
grep -q '^timeout must be a whole number' "$work/long/out/stdout"

# The command and what it starts get at most 8 processors. This machine may not have
# more, so the limit itself is tried with 1.
echo 'nproc; node -p "os.availableParallelism()"; python3 -c "import os; print(len(os.sched_getaffinity(0)))"' > "$work/cpus"
call all "$work/cpus"
[ "$(sed -n 3p "$work/all/out/stdout")" -le 8 ]
sed -i 's/^MAX_CPUS=8$/MAX_CPUS=1/' "$worker"
call one "$work/cpus"
[ "$(sed -n '3,5p' "$work/one/out/stdout")" = "$(printf '1\n1\n1')" ]
