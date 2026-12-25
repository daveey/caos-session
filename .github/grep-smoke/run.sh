#!/usr/bin/env bash
# Runs grep's worker.sh in its image with a stand-in for the caos command.
# Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
worker="$here/../../caos-tools/grep/worker.sh"
image="$1"
work="$(mktemp -d)"
mkdir -p "$work/src/sources" "$work/src/.hidden" "$work/layer 1/dir" "$work/inner"
printf 'one\r\ntwo needle\r\n' > "$work/src/a b.txt"
echo 'a needle' > "$work/src/.hidden/file"
echo '.hidden' > "$work/src/.gitignore"
printf 'needle\0' > "$work/src/binary"
printf 'tree %040d\n' 1 | tee "$work/src/sources/layer 1" "$work/layer 1/dir/inner" > "$work/src/not-a-commit"
echo 'needle in a layer' > "$work/layer 1/dir/x"
echo 'inner needle' > "$work/inner/y"
yes 'many of these lines' | head -n 20000 > "$work/layer 1/long" || true

search() {
  if [ -d "$work/cas" ]; then
    chmod -R u+w "$work/cas"  # what caos fetches is read-only
    rm -r "$work/cas"
  fi
  mkdir -p "$work/cas/args/root"
  printf '%s' "$1" > "$work/cas/args/pattern"
  docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:mode=1777,exec \
    -e PATH=/smoke:/bin -v "$here:/smoke:ro" -v "$worker:/worker.sh:ro" \
    -v "$work/src:/src:ro" -v "$work/layer 1:/layer 1:ro" -v "$work/inner:/inner:ro" -v "$work/cas:/cas" \
    --entrypoint /bin/bash "$image" /worker.sh
  cat "$work/cas/out/stdout"
}

expect() {
  if [ "$1" != "$2" ]; then
    printf 'expected:\n%s\ngot:\n%s\n' "$2" "$1"
    exit 1
  fi
}

expect "$(search 'needle( |$)')" ".hidden/file:1:a needle
a b.txt:2:two needle"$'\r'"
sources/layer 1/dir/x:1:needle in a layer
sources/layer 1/dir/inner/y:1:inner needle"
# In a job only caos can write to /cas.
[ "$(ls "$work/cas" | tr '\n' ' ')" = "args grep-scope grep-source-1 grep-source-2 out " ]
diff -r "$work/src" "$work/cas/grep-scope"
expect "$(search '^tree 0')" "not-a-commit:1:tree 0000000000000000000000000000000000000001"
expect "$(search nothing-has-this)" "no matches"
expect "$(search 'many of' | tail -n 1)" \
  "[truncated: 2176 of 20000 matching lines; narrow the pattern or search a subdirectory]"
expect "$(search '(' | head -n 1)" "grep: regex parse error:"
[ -e "$work/cas/out/failed" ]
