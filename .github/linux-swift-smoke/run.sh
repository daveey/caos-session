#!/usr/bin/env bash
# Runs linux-swift's worker.sh in its image, as an ordinary user and with a
# stand-in for the caos command.  Usage: run.sh <image>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
worker="$here/../../caos-tools/linux-swift/worker.sh"
work="$(mktemp -d)"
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
# SwiftPM deletes this file where a package has no dependency left on Linux; the call does it here.
echo '{"pins": [], "version": 3}' > "$work/src/Package.resolved"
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
