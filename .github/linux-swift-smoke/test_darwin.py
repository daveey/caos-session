"""SDK-free regression tests, run both locally and in the image smoke test."""

import importlib.util
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

TOOL = Path(sys.argv.pop(1)) if len(sys.argv) > 1 else Path("caos-tools/linux-swift")


def load(name):
    spec = importlib.util.spec_from_file_location(name, TOOL / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


builder, darwin = load("builder"), load("darwin")


class DarwinTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.top = Path(self.tmp.name)
        self.bin = self.top / "bin"
        self.bin.mkdir()

    def script(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)
        return str(path)

    def test_argument_scan(self):
        swift = self.script("swift", "printf '%s\\n' \"$@\"")
        args = self.top / "args"
        args.mkdir()
        with patch.object(builder, "BIN", self.top / "wrapper"), patch.object(builder, "ARGS", args), patch.object(builder.shutil, "which", return_value=swift):
            builder.write_swift()
        wrapper = self.top / "wrapper/swift"
        root = self.top / "darwin-sdk"
        root.mkdir()
        (root / ".ready").touch()
        wrapper.write_text(wrapper.read_text().replace("/tmp/darwin-sdk", str(root)))
        def check(command, expected):
            got = subprocess.check_output([str(wrapper), *command.split()], text=True).splitlines()
            self.assertEqual(got, expected.split())
        # SDK is optional (as on GitHub); even Darwin flags remain transparent.
        check("build --jobs 4 --swift-sdk darwin-arm64", "build --jobs 4 --swift-sdk darwin-arm64")
        check("sdk list", "sdk list")
        (args / "sdk").mkdir()
        sdkpath = f"--swift-sdks-path {root}"
        check("build --jobs 4 --swift-sdk darwin-arm64", f"build {sdkpath} --jobs 4 --swift-sdk darwin-arm64")
        check("sdk list", f"sdk list {sdkpath}")
        check("sdk --help", "sdk --help")
        check("sdk", "sdk")
        check("sdk configure --swift-sdks-path /custom darwin-arm64", "sdk configure --swift-sdks-path /custom darwin-arm64")
        check("package --swift-sdk=darwin-arm64 describe", f"package {sdkpath} --swift-sdk=darwin-arm64 describe")
        check("test --swift-sdk darwin-arm64 --swift-sdks-path /custom", "test --jobs 8 --swift-sdk darwin-arm64 --swift-sdks-path /custom")
        check("run --jobs 4 --swift-sdk darwin-arm64 App --jobs 99", f"run {sdkpath} --jobs 4 --swift-sdk darwin-arm64 App --jobs 99")
        check("run --package-path elsewhere App --swift-sdk darwin-arm64", "run --jobs 8 --package-path elsewhere App --swift-sdk darwin-arm64")
        check("run App --jobs 3", "run --jobs 8 App --jobs 3")
        check("build -- --swift-sdk darwin-arm64", "build --jobs 8 -- --swift-sdk darwin-arm64")
        check("test -j4", "test -j4")
        # No marker and a deliberately unavailable installer: Linux must never call it.
        (root / ".ready").unlink()
        check("test --filter Smoke", "test --jobs 8 --filter Smoke")

    def fixture(self):
        source = self.top / "source"
        source.mkdir()
        sdk = self.top / "MacOSX26.5.sdk"
        (sdk / "usr/lib/swift/macosx").mkdir(parents=True)
        (sdk / "usr/lib/swift/macosx/Swift.swiftmodule").touch()
        (sdk / "usr/lib/swift/shims").mkdir()
        with tarfile.open(source / "sdk.tar.gz", "w:gz") as archive:
            archive.add(sdk, arcname=sdk.name)
        host = self.top / "host"
        host.mkdir()
        for name in ["shims", "clang", *darwin.EXCLUDED]:
            (host / name).mkdir()
        swift = self.script("swift", "echo '" + json.dumps({"paths": {"runtimeResourcePath": str(host)}}) + "'")
        self.script("caos", "echo fetched >> \"$FETCH_LOG\"")
        self.script("llvm-libtool-darwin", "exit 0")
        return source, swift

    def test_transaction_and_reuse(self):
        source, swift = self.fixture()
        root, cache = self.top / "darwin-sdk", self.top / "darwin-module-cache"
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "FETCH_LOG": str(self.top / "fetches")}
        with patch.dict(os.environ, env):
            # A timeout midway through a previous install left these incomplete.
            root.mkdir()
            (root / "partial").touch()
            stale = self.top / ".darwin-sdk.staging-killed"
            stale.mkdir()
            darwin.install(source, swift, root, cache, builtins=self.top / "no-builtins")
            self.assertFalse(stale.exists())
            self.assertFalse((root / "partial").exists())
            bundle = root / "darwin-arm64.artifactbundle"
            toolset = json.loads((bundle / "toolset.json").read_text())
            self.assertNotIn("linker", toolset)
            self.assertEqual(toolset["librarian"]["path"], str(self.bin / "llvm-libtool-darwin"))
            self.assertIn(str(cache), toolset["swiftCompiler"]["extraCLIOptions"])
            self.assertEqual(json.loads((bundle / "swift-sdk.json").read_text())["schemaVersion"], "4.0")
            self.assertIn("darwin-arm64", json.loads((bundle / "info.json").read_text())["artifacts"])
            self.assertTrue((root / "swift/macosx/Swift.swiftmodule").exists())
            self.assertTrue((root / "swift/clang").exists())
            for name in darwin.EXCLUDED:
                self.assertFalse((root / "swift" / name).exists())
            self.assertTrue(cache.is_dir())
            stamp = (root / ".ready").stat().st_mtime_ns
            (cache / "retained").touch()
            # The warm call cannot even see the archive; it must not download anything.
            darwin.install(self.top / "absent", swift, root, cache, builtins=self.top / "no-builtins")
            self.assertEqual(stamp, (root / ".ready").stat().st_mtime_ns)
            self.assertTrue((cache / "retained").exists())
            self.assertEqual((self.top / "fetches").read_text().splitlines(), ["fetched"])

    def test_clang_rt_builtins(self):
        source, swift = self.fixture()
        builtins = self.top / "builtins"
        builtins.mkdir()
        (builtins / "os_version_check.c").write_text("int __isPlatformVersionAtLeast(void) { return 1; }\n")
        clang_res = self.top / "clang-res"
        (clang_res / "include").mkdir(parents=True)
        (clang_res / "lib/linux").mkdir(parents=True)
        (clang_res / "lib/darwin").mkdir(parents=True)
        clang_log = self.top / "clang.log"
        ar_log = self.top / "ar.log"
        self.script("clang", f"""
if [ "$1" = "-print-resource-dir" ]; then
  echo "{clang_res}"
  exit 0
fi
printf '%s\\n' "$*" > "{clang_log}"
out=
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ]; then out="$2"; shift 2; continue; fi
  shift
done
printf 'obj' > "$out"
""")
        self.script("clang++", "exit 0")
        self.script("llvm-ar", f'printf "%s\\n" "$*" > "{ar_log}"; touch "$2"')
        root, cache = self.top / "darwin-sdk-rt", self.top / "darwin-module-cache-rt"
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "FETCH_LOG": str(self.top / "fetches-rt")}
        with patch.dict(os.environ, env):
            darwin.install(source, swift, root, cache, builtins=builtins)
        self.assertTrue((root / "clang-rt/include").is_dir())
        self.assertTrue((root / "clang-rt/lib/linux").is_dir())
        self.assertTrue((root / "clang-rt/lib/darwin/libclang_rt.osx.a").is_file())
        self.assertIn("-target arm64-apple-macosx11.0", clang_log.read_text())
        self.assertIn("libclang_rt.osx.a", ar_log.read_text())
        toolset = json.loads((root / "darwin-arm64.artifactbundle/toolset.json").read_text())
        self.assertIn(str(root / "clang-rt"), toolset["swiftCompiler"]["extraCLIOptions"])
        self.assertIn(str(root / "clang-rt"), toolset["cCompiler"]["extraCLIOptions"])
        self.assertIn(str(root / "clang-rt"), toolset["cxxCompiler"]["extraCLIOptions"])

    def test_cleanup_preserves_sdk_not_swiftpm_settings(self):
        for name in ["darwin-sdk", "darwin-module-cache", ".swiftpm"]:
            (self.top / name).mkdir()
            (self.top / name / "sentinel").touch()
        with patch.object(builder, "TMP", self.top), patch.object(builder, "CACHE", self.top / "cache"):
            builder.clean_up(builder.KEEP_IN_TMP)
        self.assertTrue((self.top / "darwin-sdk/sentinel").exists())
        self.assertTrue((self.top / "darwin-module-cache/sentinel").exists())
        self.assertFalse((self.top / ".swiftpm").exists())

    def test_failed_unpack_is_not_ready(self):
        source, swift = self.fixture()
        (source / "sdk.tar.gz").write_bytes(b"interrupted archive")
        root = self.top / "darwin-sdk"
        with (
            patch.dict(os.environ, {"PATH": f"{self.bin}:{os.environ['PATH']}", "FETCH_LOG": str(self.top / "fetches")}),
            self.assertRaises(subprocess.CalledProcessError),
        ):
            darwin.install(source, swift, root, self.top / "cache")
        self.assertFalse((root / ".ready").exists())
        self.assertFalse(list(self.top.glob(".darwin-sdk.staging-*")))


if __name__ == "__main__":
    unittest.main()
