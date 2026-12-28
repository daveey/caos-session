#!/usr/bin/env bash
# Runs linux-swift's worker.sh and builder.py in the builder's image, as an ordinary user
# and with a stand-in for the caos command (linux-rust's).  Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tool="$here/../../caos-tools/linux-swift"
work="$(mktemp -d)"
cd "$work"
mkdir -p cas tool layer/bin layer/usr/bin jobs src/one/Sources/Smoke src/one/Tests/SmokeTests
cp "$tool/worker.sh" "$tool/builder.py" "$tool/darwin.py" tool/
cp "$here/test_darwin.py" tool/

# The layer that Chaos adds (std/flake-builder): in it /bin is a directory, not Ubuntu's link.
install -m 755 "$here/../linux-rust-smoke/caos" layer/usr/bin/caos
ln -s /usr/bin/caos layer/bin/caos
ln -s /bin/env layer/usr/bin/env
printf 'FROM %s\nCOPY layer/ /\n' "$1" > Dockerfile
docker build -q -t linux-swift-smoke . > /dev/null

cat > src/one/Package.swift <<'END'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Smoke", targets: [
    .target(name: "Smoke"),
    .testTarget(name: "SmokeTests", dependencies: ["Smoke"]),
])
END
echo 'public let answer = 42' > src/one/Sources/Smoke/Smoke.swift
cat > src/one/Tests/SmokeTests/SmokeTests.swift <<'END'
import FoundationNetworking
import XCTest
import Smoke
final class SmokeTests: XCTestCase {
    func testAnswer() { print("answer \(answer)"); XCTAssertEqual(answer, 42) }
    // As in Relay and Midas: a Python server that the test starts and asks.
    func testPythonServer() async throws {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-u", "-c", """
            import http.server
            class H(http.server.BaseHTTPRequestHandler):
                def do_GET(self): self.send_response(200); self.end_headers(); self.wfile.write(b'hello')
                def log_message(self, *a): pass
            s = http.server.HTTPServer(('127.0.0.1', 0), H); print(s.server_port); s.serve_forever()
            """]
        process.standardOutput = out
        try process.run()
        // terminate() isn't enough: the server would live on and `swift test` wait for it.
        defer { kill(process.processIdentifier, SIGKILL) }
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "hello")
    }
}
END
# On Linux SwiftPM deletes this file or drops pins from it; the calls do that here.
echo '{"originHash": "a", "pins": [{"identity": "one"}, {"identity": "two"}], "version": 3}' > src/one/Package.resolved
cp -R src/one src/two
echo 'public let answer = 43' > src/two/Sources/Smoke/Smoke.swift
touch src/one/only-in-one
cp -R src/one src/linked
mkdir src/linked/linked
ln -s ../Package.resolved src/linked/linked/Package.resolved
echo 'worker:x:1000:1000::/tmp:/bin/bash' > passwd

job() { # <n> <tree> <cmd>
  mkdir "jobs/$1"
  printf %s "$2" > "jobs/$1/root"
  printf %s "$3" > "jobs/$1/cmd"
}
job 1 one 'rm Package.resolved; swift test 2>&1; code=$?; for t in git curl jq rg clang awk; do "$t" --version > /dev/null || exit 1; done; ls -A; echo changed > file
  echo x > /tmp/leftover; git config --global a.b leak; (setsid sleep 1000 > /dev/null 2>&1 &); exit $code'
# The same tree again: .build/ and SwiftPM's cache are there, the rest is gone.
# (The made-up Package.resolved goes first: SwiftPM can't read it.)
job 2 one 'rm Package.resolved; swift test 2>&1; code=$?; ls -A /tmp; ls /tmp/swiftpm-cache; git config --global a.b; cat /proc/[0-9]*/comm; exit $code'
job 3 two 'rm Package.resolved; swift test 2>&1; code=$?; ls; exit $code'
job 4 one 'sleep 60'
printf 2 > jobs/4/timeout
# What a command prints before it leaves a program running arrives, and a
# write-protected build folder is no obstacle. Lost pins come back.
job 5 one 'mkdir -p .build/a; touch .build/a/b; chmod 555 .build/a; sed -i "s/, {\"identity\": \"two\"}//" Package.resolved; ! grep two Package.resolved; echo printed; sleep 60 &'
# `swift build`, `test` and `run` get --jobs, unless the command names a number. In `run`,
# what follows the program's name is the program's.
job 6 one 'for a in "build --version" "test -j 3" "run --jobs=3" "package --version" "run App --jobs 3" "run --jobs 3 App" "run -c release App -j1" "test --jobs=2"; do timeout 60 bash -x "$(command -v swift)" $a 2>&1 | grep "^+ exec"; done'
# What isn't a loss stays: another pin or hash, a link, a folder in the file's place.
job 7 linked 'sed -i s/two/three/ Package.resolved'
job 8 linked 'sed -i "s/\"a\"/\"b\"/" Package.resolved'
job 9 linked 'rm Package.resolved; mkdir Package.resolved; touch Package.resolved/x'
job 10 one 'true'
printf ../outside > jobs/10/cwd
# The command gets at most 8 processors.
job 11 one nproc
printf refs/caos/linux-swift/q > jobs/2/queue
printf '1 call-2' > jobs/2/claim
cp -R jobs/1 cas/args
printf 0123456789abcdef > cas/args/builder
chmod -R a+rwX .

in_image() { # <program> <script in tool/>
  docker run --rm --user 1000:1000 --tmpfs /tmp:mode=1777,exec -e LINUX_SWIFT_TIMEOUT=600 \
    -v "$work/tool:/tool:ro" -v "$work/passwd:/etc/passwd:ro" -v "$work/src:/src:ro" \
    -v "$work/jobs:/jobs:ro" -v "$work/${CAS:-cas}:/cas" -e SMOKE_LAZY="${LAZY:-}" \
    --entrypoint "/bin/$1" linux-swift-smoke "/tool/$2"
}

# The builder's name for each of these trees: <expected> <manifest>=<its text>...
name_of() {
  local expected="$1" manifest file dir="names/$((++names))"
  shift
  mkdir -p "src/$dir/docs" "$dir/args"
  for manifest in "$@"; do
    file="src/$dir/${manifest%%=*}"
    mkdir -p "$(dirname "$file")"
    printf '%b\n' "${manifest#*=}" > "$file"
  done
  printf %s "$dir" > "$dir/args/root"
  printf 'swift test' > "$dir/args/cmd"
  cp cas/args/builder "$dir/args/"
  chmod -R a+rwX "$dir" "src/$dir"
  CAS="$dir" LAZY=1 in_image bash worker.sh
  if ! grep -qx -- "--affinity=$expected/0123456789ab" "$dir/request"; then
    echo "expected the name $expected, got:"; cat "$dir/request"; return 1
  fi
}
names=0
name_of Top 'Package.swift=let package = Package(name: "Top")' 'a/Package.swift=Package(name: "other")'
name_of Lines 'Package.swift=// Package(name: "no")\nlet name = "no"\nlet package = Package(\n    // name: "no"\n    name: "Lines",\n    targets: [.target(name: "no")])'
# None at the top: the nearest, then the first by path, whatever order they were made in.
name_of core/Core 'core/Package.swift=Package(name: "Core")' 'ios/ffi/Package.swift=Package(name: "Ffi")'
name_of a/First 'b/Package.swift=Package(name: "Second")' 'a/Package.swift=Package(name: "First")'
# A manifest without a name to read: the folder's.
name_of pkg/kit/kit 'pkg/kit/Package.swift=let package = Package(name: title)'
# None, or too deep, or hidden.
name_of no-package
name_of no-package 'a/b/c/Package.swift=Package(name: "deep")' '.cache/Package.swift=Package(name: "hidden")'

# The builder for each state of the queue, or "wait": <expected> <seconds since the
# call> <claim or end, with its age in place of a time>...
builder_of() {
  local expected="$1" age="$2" line word now=$EPOCHSECONDS dir="queue/$((++queues))" name got
  shift 2
  mkdir -p "$dir/args" "$dir/refs" "$dir/objects"
  cp cas/args/builder cas/args/root "$dir/args/"
  printf 'swift test' > "$dir/args/cmd"
  printf 300 > "$dir/args/timeout"
  printf first-oid > "$dir/args/first-args"
  printf Smoke > "$dir/args/queue"
  printf %s "$((now - age))" > "$dir/args/sent"
  printf 0 > "$dir/args/round"
  name="$(printf Smoke/0123456789ab | sha1sum)"
  printf before > "$dir/refs/${name%% *}"
  printf 'commit 0\ntree x\n\nqueue\n\n' > "$dir/objects/before"
  for line in "$@"; do
    for word in $line; do
      if [[ "$word" =~ ^[0-9]+s$ ]]; then word=$((now - ${word%s})); fi
      printf '%s ' "$word"
    done
    echo
  done >> "$dir/objects/before"
  chmod -R a+rwX "$dir"
  CAS="$dir" in_image bash worker.sh
  if [ -e "$dir/wait" ]; then
    got='wait'
  else
    grep -qx -- '--timeout:@=/cas/args/timeout' "$dir/request"
    case "$(grep -- --affinity= "$dir/request")" in
      --affinity=Smoke/0123456789ab) got=1 ;;
      --affinity=Smoke/0123456789ab/2) got=2 ;;
      *) got=unknown ;;
    esac
  fi
  if [ "$got" != "$expected" ]; then echo "expected builder $expected, got $got for: $age $*"; return 1; fi
}
queues=0
builder_of 1 0
builder_of wait 0 'runs 1 a 10s 10s warm' 'ended 1 20s'
builder_of 2 60 'runs 1 a 70s 10s warm'
builder_of wait 285 'runs 1 a 360s 10s cold'
builder_of wait 0 'runs 1 a 10s 10s warm' 'runs 2 b 10s 10s warm'

# A timeout out of range is refused.
for bad in 0 1501 2m; do
  mkdir -p "bad/$bad/args"
  cp cas/args/builder cas/args/root cas/args/cmd "bad/$bad/args/"
  printf %s "$bad" > "bad/$bad/args/timeout"
  # Not all of bad/: an earlier result there belongs to the container's user.
  chmod -R a+rwX "bad/$bad"
  CAS="bad/$bad" in_image bash worker.sh
  grep -q 'timeout must be' "bad/$bad/out/stdout"
done

printf 'python3 /tool/test_darwin.py /tool\n' > tool/test-darwin.sh
in_image bash test-darwin.sh
in_image bash worker.sh
grep -qx -- '--affinity=Smoke/0123456789ab' cas/request
in_image python3 builder.py

for n in $(seq 11); do
  echo "== call $n"
  cat "cas/done/$n/stdout"
done
says() { grep -Eq -- "$2" "cas/done/$1/stdout"; }
lacks() { if says "$@"; then echo "call $1 must not say '$2'"; return 1; fi; }
says 1 '^exit: 0$'
says 1 'Executed 2 tests, with 0 failures'
says 1 '^\.build$'
says 1 'empty \.build/'
[ "$(cat cas/new-tree-1/file)" = changed ]
[ ! -e cas/new-tree-1/.build ]
cmp src/one/Package.resolved cas/new-tree-1/Package.resolved
# Nothing is compiled again, and only SwiftPM's cache outlives a call outside the checkout.
says 2 '^exit: 0$'
says 2 'warm \.build/, builder 1 of 2'
says 2 '^org\.swift\.swiftpm$'
# No build step runs again. Swift 6.3.2 lists these two of its own on every build.
if grep -E '^\[[0-9]+ ?/ ?[0-9]+\]' cas/done/2/stdout |
  grep -Ev '^\[0/[0-9]+\] (Planning build|Write swift-version-[0-9A-F]+\.txt)$'; then
  echo "call 2 built again"; exit 1
fi
lacks 2 '^(leftover|leak|sleep|\.gitconfig)$'
# Another tree: what differs is compiled again, and no file is left over.
says 3 '^answer 43$'
says 3 '^exit: 1$'
lacks 3 '^(only-in-one|file)$'
says 4 '^exit: 124$'
says 4 'stopped after 2s'
says 5 '^exit: 0$'
says 5 '^printed$'
says 5 'restored Package\.resolved'
[ ! -e cas/new-tree-5/.build ]
cmp src/one/Package.resolved cas/new-tree-5/Package.resolved
diff - <(grep '^+ exec' cas/done/6/stdout) <<'END'
+ exec /usr/bin/swift build --jobs 8 --version
+ exec /usr/bin/swift test -j 3
+ exec /usr/bin/swift run --jobs=3
+ exec /usr/bin/swift package --version
+ exec /usr/bin/swift run --jobs 8 App --jobs 3
+ exec /usr/bin/swift run --jobs 3 App
+ exec /usr/bin/swift run --jobs 8 -c release App -j1
+ exec /usr/bin/swift test --jobs=2
END
grep -q three cas/new-tree-7/Package.resolved
[ -L cas/new-tree-7/linked/Package.resolved ]
grep -q '"b"' cas/new-tree-8/Package.resolved
says 9 '^exit: 0$'
[ -e cas/new-tree-9/Package.resolved/x ]
for n in 7 8 9; do lacks "$n" restored; done
says 10 'cwd must be a relative path'
[ -e cas/done/10/failed ]
[ "$(sed -n 3p cas/done/11/stdout)" -le 8 ]

# This machine may not have more than 8 processors, so the limit itself is tried with 1.
sed -i 's/^MAX_CPUS = 8$/MAX_CPUS = 1/' tool/builder.py
mkdir cas-one
cp -R jobs/11 cas-one/args
rm -r jobs
mkdir jobs
chmod -R a+rwX cas-one
CAS=cas-one in_image python3 builder.py
[ "$(sed -n 3p cas-one/done/1/stdout)" = 1 ]
