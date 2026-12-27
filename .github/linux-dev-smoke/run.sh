#!/usr/bin/env bash
# Runs linux-dev's worker.sh and builder.py in its image, as an ordinary user and with the
# stand-in for the caos command of linux-rust's smoke test.  Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
standin="$(cd "$here/../linux-rust-smoke" && pwd)"
image="$1"
work="$(mktemp -d)"
cd "$work"
mkdir tool src src/one
cp "$here/../../caos-tools/linux-dev/"{worker.sh,builder.py} tool/
echo original > src/one/file
mkdir src/one/sub
echo x > src/one/sub/inside
printf '.venv/\nnode_modules/\n' > src/one/.gitignore
echo 'worker:x:1000:1000::/tmp:/bin/bash' > passwd
chmod -R a+rwX .

# in_image <cas> <jobs> <program> <script> [docker argument]...
in_image() {
  local cas="$1" jobs="$2" program="$3" script="$4"
  shift 4
  chmod -R a+rwX "$work/$cas"
  # DOCKER_ARGS: for a machine that reaches the network only through a proxy.
  # shellcheck disable=SC2086
  docker run --rm ${DOCKER_ARGS:-} "$@" --user 1000:1000 --tmpfs /tmp:mode=1777,exec \
    -e PATH=/smoke:/bin -v "$standin:/smoke:ro" -v "$work/tool:/tool:ro" \
    -v "$work/passwd:/etc/passwd:ro" -v "$work/src:/src:ro" -v "$work/$jobs:/jobs:ro" \
    -v "$work/$cas:/cas" --entrypoint "/bin/$program" "$image" "/tool/$script"
}

# job <jobs> <n> <cmd> [timeout] [cwd]: the arguments of one call of a slot.
job() {
  local dir="$1/$2"
  mkdir -p "$dir"
  printf one > "$dir/root"
  printf %s "$3" > "$dir/cmd"
  printf slot > "$dir/affinity"
  if [ -n "${4:-}" ]; then printf %s "$4" > "$dir/timeout"; fi
  if [ -n "${5:-}" ]; then printf %s "$5" > "$dir/cwd"; fi
}

# slot <jobs> [docker argument]...: one container that runs all of its calls.
slot() {
  local jobs="$1" cas="cas-$1"
  shift
  mkdir -p "$cas/refs" "$cas/objects"
  cp -R "$jobs/1" "$cas/args"
  chmod -R a+rX "$jobs"
  in_image "$cas" "$jobs" python3 builder.py "$@"
}

show() { cat "cas-$1/done/$2/stdout"; }
says() {
  if ! grep -Eq -- "$3" "cas-$1/done/$2/stdout"; then echo "$1 $2 must say '$3'"; return 1; fi
}
lacks() {
  if grep -Eq -- "$3" "cas-$1/done/$2/stdout"; then echo "$1 $2 must not say '$3'"; return 1; fi
}

# The programs, in the first call of a slot.
job main 1 "$(cat "$here/cmd")
mkdir .venv node_modules && touch .venv/a node_modules/b
(setsid sleep 1000 &)"
printf refs/caos/linux-dev/q > main/1/queue
printf '1 call-1' > main/1/claim
# The caches are there, and serve a call without a download. Nothing else is.
job main 2 'ls -A /tmp; ls -A; cat /proc/[0-9]*/comm
uv venv -q .venv && uv pip install -q --offline --python .venv/bin/python ruff==0.8.4 && .venv/bin/ruff --version
npm install --silent --offline --no-save playwright@1.65.2 && node -e "require(\"playwright\").chromium.launch().then(async b => { console.log(\"cached browser\", b.version() > \"\"); await b.close(); })"
"$CHROMIUM_PATH" --version'
job main 3 'sleep 60' 2
job main 4 true '' ../outside
job main 5 'pwd' '' sub
job main 6 'nproc; node -p "os.availableParallelism()"; python3 -c "import os; print(len(os.sched_getaffinity(0)))"'
# What a command closes or leaves outside the checkout and the caches is gone.
job main 7 'mkdir -p ~/.cache/x /tmp/closed /tmp/uv-cache/shut; touch /tmp/closed/y /var/tmp/z; git config --global a.b leak
  chmod 000 /tmp/closed /tmp/uv-cache/shut'
job main 8 'ls -A /tmp /var/tmp; git config --global a.b; test -r /tmp/uv-cache/shut && echo open'
slot main
for n in $(seq 8); do echo "== call $n"; show main "$n"; done

says main 1 '^exit: 0$'
says main 1 '^postgres says 42$'
says main 1 '^ready-made node says 42$'
says main 1 '^numpy says 42$'
says main 1 '^ffmpeg wrote mp3$'
says main 1 '^headless browser says 42$'
says main 1 '^window browser says 42$'
says main 1 'own browser says 42'
says main 1 '^timing: fetch [0-9.]+s, copy [0-9.]+s, command [0-9.]+s, clean [0-9.]+s, save [0-9.]+s \(slot 1, call 1 of this container\)$'
[ "$(cat cas-main/new-tree-1/file)" = changed ]
[ ! -e cas-main/new-tree-1/.venv ]
[ ! -e cas-main/new-tree-1/node_modules ]
says main 2 '^exit: 0$'
says main 2 '^ms-playwright$'
says main 2 '^npm-cache$'
says main 2 '^uv-cache$'
says main 2 '^ruff 0\.8\.4$'
says main 2 '^cached browser true$'
lacks main 2 '^(web|venv|pg|xdist|\.cache|\.venv|node_modules|sleep|postgres|Xvfb)$'
says main 3 '^exit: 124$'
says main 3 'timed out after 2s'
says main 4 'cwd must be a relative path'
[ -e cas-main/done/4/failed ]
says main 5 '/work/sub$'
[ "$(sed -n 3p cas-main/done/6/stdout)" -le 8 ]
says main 8 '^uv-cache$'
says main 8 '^open$'
lacks main 8 '^(closed|leak|z|\.cache|\.gitconfig)$'
# The claim of the first call is gone, and the slot says when it was last used.
head="$(cat cas-main/refs/q)"
grep -qE '^ended 1 [0-9]{10}$' "cas-main/objects/$head"
if grep -E '^(claim|runs) ' "cas-main/objects/$head"; then echo "a finished call stayed"; exit 1; fi

# Caches over the cap are removed.
job full 1 'mkdir -p /tmp/uv-cache /tmp/ms-playwright; head -c 2000000 /dev/zero > /tmp/uv-cache/big'
job full 2 'ls -A /tmp'
slot full -e LINUX_DEV_CACHE_BYTES=1000000
says full 2 '^exit: 0$'
lacks full 2 '^(uv-cache|ms-playwright)$'

# The command and what it starts get at most 8 processors. This machine may not have
# more, so the limit itself is tried with 1.
sed -i 's/^MAX_CPUS = 8$/MAX_CPUS = 1/' tool/builder.py
job cpus 1 "$(cat main/6/cmd)"
slot cpus
[ "$(sed -n '3,5p' cas-cpus/done/1/stdout)" = "$(printf '1\n1\n1')" ]

# A call without `affinity` ends with its container, without `caos next`.
job own 1 'echo alone'
rm own/1/affinity
slot own
grep -q '^alone$' cas-own/out/stdout
grep -q '(own container)$' cas-own/out/stdout
[ ! -e cas-own/done ]

# The slot for each state of the queue, or "own": <expected> <claim, runs or ended, with
# its age in place of a time>...
slot_of() {
  local expected="$1" line word now dir="queue/$((++queues))" got
  shift
  mkdir -p "$dir/args" "$dir/refs" "$dir/objects"
  printf one > "$dir/args/root"
  printf 0123456789abcdef > "$dir/args/builder"
  printf true > "$dir/args/cmd"
  printf 300 > "$dir/args/timeout"
  now="$(date +%s)"
  if [ "$#" != 0 ]; then
    printf before > "$dir/refs/0123456789ab"
    printf 'commit 0\ntree x\n\nqueue\n\n' > "$dir/objects/before"
    for line in "$@"; do
      for word in $line; do
        if [[ "$word" =~ ^[0-9]+s$ ]]; then word=$((now - ${word%s})); fi
        printf '%s ' "$word"
      done
      echo
    done >> "$dir/objects/before"
  fi
  if [ -n "${RACE:-}" ]; then printf before > "$dir/race"; fi
  in_image "$dir" main bash worker.sh -e "SMOKE_NO_REFS=${NO_REFS:-}"
  grep -qx -- '--base:@=/cas/args/builder' "$dir/request"
  grep -qx -- '--timeout:@=/cas/args/timeout' "$dir/request"
  got="$(sed -n 's|^--affinity=linux-dev/0123456789ab/||p' "$dir/request")"
  if [ -z "$got" ]; then
    got=own
    if grep -Eq -- '^--(affinity|claim|queue)' "$dir/request"; then cat "$dir/request"; return 1; fi
  else
    grep -qx -- '--queue=refs/caos/linux-dev/0123456789ab' "$dir/request"
    grep -qE -- "^--claim=$got " "$dir/request"
  fi
  if [ "$got" != "$expected" ]; then echo "expected slot $expected, got $got for: $*"; return 1; fi
}
queues=0
slot_of 1
slot_of 3 'ended 2 200s' 'ended 3 100s'
slot_of 2 'claim 1 a 10s'
slot_of 1 'runs 2 a 10s' 'ended 2 50s'
busy=('runs 1 a 10s' 'claim 2 b 10s' 'runs 3 c 10s')
slot_of 4 "${busy[@]}"
slot_of own "${busy[@]}" 'claim 4 d 10s'
slot_of 1 'claim 1 a 1801s'
slot_of 1 'runs 1 a 181s'
RACE=1 slot_of 2 'claim 1 a 10s'
NO_REFS=1 slot_of own

# Refused before a builder is asked.
mkdir -p refused/args
printf one > refused/args/root
printf true > refused/args/cmd
printf 1501 > refused/args/timeout
in_image refused main bash worker.sh
grep -q '^timeout must be a whole number' refused/out/stdout
[ ! -e refused/request ]
