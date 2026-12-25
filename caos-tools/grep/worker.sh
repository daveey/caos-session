#!/usr/bin/env bash
# caos-std/grep answers the same call, but runs several jobs for each directory (std/tree-map),
# so one search of a large repository queues hundreds of them. This is one job.
set -euo pipefail

CAS="${CAOS_CAS_DIR:-/cas}"
RES="$(mktemp -d)"
OUT="$(mktemp)"
MAX_BYTES=99000  # with the last line below 100 KB, where a session cuts by itself

answer() {
  caos put "$RES" "$CAS/out"
  exit 0
}

# A call the model got wrong is an answer, not a failed job.
refuse() {
  printf 'grep: %s\n' "$1" > "$RES/stdout"
  printf 'grep failed\n' > "$RES/failed"
  answer
}

if [ ! -e "$CAS/args/pattern" ]; then
  refuse 'grep needs a string `pattern`'
fi
caos get "$CAS/args/pattern"
# With the end marked, because $(...) would drop newlines that belong to the pattern.
PATTERN="$(cat "$CAS/args/pattern"; printf x)"
PATTERN="${PATTERN%x}"
if [ ! -e "$CAS/args/root" ]; then
  refuse 'nothing is at the root path. Check it with ls on the directory above it'
fi

ROOT="$CAS/grep-scope"
if ! ERR="$(caos resolve "$(caos hash "$CAS/args/root")" "" "$ROOT" 2>&1)"; then
  refuse "the root: ${ERR#caos: }"
fi
caos get -r "$ROOT"

# Every file of the tree counts, as committed: no ignore files, no hidden ones left out.
RG=(rg --no-config --no-ignore --hidden --color never)
MATCH=(--crlf --no-heading --line-number --max-columns 1000 --max-columns-preview --regexp "$PATTERN")

search() {  # rg's arguments. Without a path or input to read, rg searches the working directory.
  local rc=0 err
  "${RG[@]}" "${MATCH[@]}" "$@" < /dev/null >> "$OUT" 2> "$RES/err" || rc=$?
  err="$(cat "$RES/err")"
  rm "$RES/err"
  if [ "$rc" -gt 1 ]; then
    refuse "${err#rg: }"
  fi
}

if [ -d "$ROOT" ]; then
  # A source tree inside the root (sources/<repo>/<layer> under `.`) is there only as a file with
  # its raw commit, so each is fetched and searched by itself. /cas is read-only for this script:
  # links in VIEW give the fetched trees the paths they have under the root.
  VIEW="$(mktemp -d)"
  COMMITS="$(mktemp)"
  DIRS=("$ROOT")
  PREFIXES=("")
  for ((i = 0; i < ${#DIRS[@]}; i++)); do
    DIR="${DIRS[i]}"
    PREFIX="${PREFIXES[i]}"
    SKIP=()
    cd "$DIR"
    "${RG[@]}" --null --files-with-matches --multiline --regexp '\Atree [0-9a-f]{40}\n' \
      < /dev/null > "$COMMITS" || [ $? -eq 1 ]
    while IFS= read -r -d '' FOUND; do
      if [ "$(caos kind "$DIR/$FOUND")" != commit ]; then
        continue
      fi
      TREE="$CAS/grep-source-${#DIRS[@]}"
      caos resolve "$(caos hash "$DIR/$FOUND")" "" "$TREE"
      caos get -r "$TREE"
      DIRS+=("$TREE")
      PREFIXES+=("$PREFIX$FOUND/")
      # As a glob, with `?` for every character that could mean something in one.
      SKIP+=(--glob "!/$PREFIX${FOUND//[^A-Za-z0-9_.\/ -]/?}")
    done < "$COMMITS"
    if [ -z "$PREFIX" ]; then
      search --with-filename --sort path "${SKIP[@]}"
    else
      LINK="$VIEW/$i"
      mkdir -p "$LINK/$(dirname "$PREFIX")"
      ln -s "$DIR" "$LINK/${PREFIX%/}"
      cd "$LINK"
      search --with-filename --sort path "${SKIP[@]}" -- "$PREFIX"
    fi
  done
else
  search --no-filename -- "$ROOT"
fi

SIZE="$(stat -c %s "$OUT")"
if [ "$SIZE" -eq 0 ]; then
  printf 'no matches\n' > "$RES/stdout"
elif [ "$SIZE" -le "$MAX_BYTES" ]; then
  mv "$OUT" "$RES/stdout"
else
  # Whole lines only.
  SHOWN="$(head -c "$MAX_BYTES" "$OUT" | wc -l)"
  {
    head -n "$SHOWN" "$OUT"
    printf '\n[truncated: %s of %s matching lines; narrow the pattern or search a subdirectory]\n' \
      "$SHOWN" "$(wc -l < "$OUT")"
  } > "$RES/stdout"
fi
answer
