#!/usr/bin/env bash
# Runs linux-dev's worker.sh in its image, as an ordinary user and with a
# stand-in for the caos command.  Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
worker="$here/../../caos-tools/linux-dev/worker.sh"
work="$(mktemp -d)"
mkdir -p "$work/cas/args/root" "$work/src"
echo original > "$work/src/file"
cp "$here/cmd" "$work/cas/args/cmd"
echo 'worker:x:1000:1000::/tmp:/bin/bash' > "$work/passwd"
chmod -R a+rwX "$work"

docker run --rm --user 1000:1000 --tmpfs /tmp:mode=1777,exec \
  -e PATH=/smoke:/bin -v "$here:/smoke:ro" -v "$worker:/worker.sh:ro" \
  -v "$work/passwd:/etc/passwd:ro" -v "$work/src:/src:ro" -v "$work/cas:/cas" \
  --entrypoint /bin/bash "$1" /worker.sh

out="$(cat "$work/cas/out/stdout")"
printf '%s\n' "$out"
grep -q '^exit: 0$' <<< "$out"
grep -q '^postgres says 42$' <<< "$out"
grep -q '^ready-made node says 42$' <<< "$out"
grep -Eq '^timing: fetch [0-9.]+s, copy [0-9.]+s, command [0-9.]+s, clean [0-9.]+s, save [0-9.]+s$' <<< "$out"
[ "$(cat "$work/cas/newtree/file")" = changed ]
