#!/usr/bin/env bash
# Runs linux-swift's worker.sh in its image, as an ordinary user and with a
# stand-in for the caos command.  Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
worker="$work/worker.sh"
cp "$here/../../caos-tools/linux-swift/worker.sh" "$worker"
mkdir -p "$work/layer/bin" "$work/layer/usr/bin" "$work/src/Sources/Smoke" "$work/src/Tests/SmokeTests"

# The layer that Chaos adds (std/flake-builder): in it /bin is a directory, not Ubuntu's link.
install -m 755 "$here/caos" "$work/layer/usr/bin/caos"
ln -s /usr/bin/caos "$work/layer/bin/caos"
ln -s /bin/env "$work/layer/usr/bin/env"
printf 'FROM %s\nCOPY layer/ /\n' "$1" > "$work/Dockerfile"
docker build -q -t linux-swift-smoke "$work" > /dev/null

cat > "$work/src/Package.swift" <<'END'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Smoke", targets: [
    .target(name: "Smoke"),
    .testTarget(name: "SmokeTests", dependencies: ["Smoke"]),
])
END
echo 'public let answer = 42' > "$work/src/Sources/Smoke/Smoke.swift"
cat > "$work/src/Tests/SmokeTests/SmokeTests.swift" <<'END'
import FoundationNetworking
import XCTest
import Smoke
final class SmokeTests: XCTestCase {
    func testAnswer() { XCTAssertEqual(answer, 42) }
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
echo '{"originHash": "a", "pins": [{"identity": "one"}, {"identity": "two"}], "version": 3}' > "$work/src/Package.resolved"
echo 'worker:x:1000:1000::/tmp:/bin/bash' > "$work/passwd"

# call <dir> <cmd> <limit>: one call; its arguments and result are in $work/<dir>.
call() {
  local cas="$work/$1"
  mkdir -p "$cas/args/root"
  printf %s "$2" > "$cas/args/cmd"
  chmod a+rx "$work"
  chmod -R a+rwX "$cas"
  docker run --rm --user 1000:1000 --tmpfs /tmp:mode=1777,exec -e LINUX_SWIFT_TIMEOUT="$3" \
    -v "$worker:/worker.sh:ro" -v "$work/passwd:/etc/passwd:ro" -v "$work/src:/src:ro" \
    -v "$cas:/cas" --entrypoint /bin/bash linux-swift-smoke /worker.sh
}

call test 'rm Package.resolved; swift test 2>&1; code=$?; for t in git curl jq rg clang awk; do "$t" --version > /dev/null || exit 1; done; ls -A; echo changed > file; exit $code' 600
out="$(cat "$work/test/out/stdout")"
printf '%s\n' "$out"
grep -q '^exit: 0$' <<< "$out"
grep -q 'Executed 2 tests, with 0 failures' <<< "$out"
grep -q '^\.build$' <<< "$out"
[ "$(cat "$work/test/newtree/file")" = changed ]
[ ! -e "$work/test/newtree/.build" ]
cmp "$work/src/Package.resolved" "$work/test/newtree/Package.resolved"

call short 'sleep 60' 2
grep -q '^exit: 124$' "$work/short/out/stdout"
grep -q 'stopped after 2s' "$work/short/out/stdout"

# What a command prints before it leaves a program running arrives, and a
# write-protected build folder is no obstacle. Lost pins come back.
call left 'mkdir -p .build/a; touch .build/a/b; chmod 555 .build/a; sed -i "s/, {\"identity\": \"two\"}//" Package.resolved; ! grep two Package.resolved; echo printed; sleep 60 &' 30
grep -q '^exit: 0$' "$work/left/out/stdout"
grep -q '^printed$' "$work/left/out/stdout"
[ ! -e "$work/left/newtree/.build" ]
cmp "$work/src/Package.resolved" "$work/left/newtree/Package.resolved"
grep -q 'restored Package.resolved' "$work/left/out/stdout"

# `swift build`, `test` and `run` get --jobs, unless the command names a number.
call jobs 'for a in "build --version" "test -j 3" "run --jobs=3" "package --version"; do timeout 60 bash -x "$(command -v swift)" $a 2>&1 | grep "^+ exec"; done' 60
grep -v '^+ exec' "$work/jobs/out/stdout" | head -3
diff - <(grep '^+ exec' "$work/jobs/out/stdout") <<'END'
+ exec /usr/bin/swift build --jobs 8 --version
+ exec /usr/bin/swift test -j 3
+ exec /usr/bin/swift run --jobs=3
+ exec /usr/bin/swift package --version
END

# What isn't a loss stays: another pin or hash, a link, a folder in the file's place.
mkdir "$work/src/linked"
ln -s ../Package.resolved "$work/src/linked/Package.resolved"
call pin 'sed -i s/two/three/ Package.resolved' 30
grep -q three "$work/pin/newtree/Package.resolved"
[ -L "$work/pin/newtree/linked/Package.resolved" ]
call hash 'sed -i "s/\"a\"/\"b\"/" Package.resolved' 30
grep -q '"b"' "$work/hash/newtree/Package.resolved"
call folder 'rm Package.resolved; mkdir Package.resolved; touch Package.resolved/x' 30
grep -q '^exit: 0$' "$work/folder/out/stdout"
[ -e "$work/folder/newtree/Package.resolved/x" ]
for quiet in pin hash folder; do ! grep restored "$work/$quiet/out/stdout" || exit 1; done

# The command gets at most 8 processors. This machine may not have more, so the limit
# itself is tried with 1.
call all nproc 30
[ "$(sed -n 3p "$work/all/out/stdout")" -le 8 ]
sed -i 's/^MAX_CPUS=8$/MAX_CPUS=1/' "$worker"
call one nproc 30
[ "$(sed -n 3p "$work/one/out/stdout")" = 1 ]
