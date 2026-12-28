"""Lazy, transactional Swift SDK installation; also executed by the swift wrapper."""

import fcntl
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

SDK_ROOT = Path("/tmp/darwin-sdk")
MODULE_CACHE = Path("/tmp/darwin-module-cache")
EXCLUDED = {"dispatch", "os", "Block", "CoreFoundation", "_foundation_unicode", "_FoundationCShims", "linux"}


def install(source, swift, root=SDK_ROOT, module_cache=MODULE_CACHE):
    """Publish only a complete SDK. The lock lives outside the renamed directory.

    A killed installer can leave staging debris, never a .ready SDK. The next installer
    removes that debris under the same lock. Nothing is fetched on the warm path.
    """
    root.parent.mkdir(parents=True, exist_ok=True)
    with (root.parent / f".{root.name}.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if (root / ".ready").is_file():
            return
        for stale in root.parent.glob(f".{root.name}.staging-*"):
            shutil.rmtree(stale)
        if root.exists():
            shutil.rmtree(root)
        stage = Path(tempfile.mkdtemp(prefix=f".{root.name}.staging-", dir=root.parent))
        try:
            subprocess.run(["caos", "get", "-r", str(source)], check=True)
            archives = [p for p in source.iterdir() if p.is_file()]
            if len(archives) != 1:
                raise RuntimeError("Darwin SDK input must contain exactly one archive")
            unpack = stage / "sdk"
            unpack.mkdir()
            subprocess.run(["tar", "-xf", str(archives[0]), "-C", str(unpack)], check=True)
            sdks = list(unpack.glob("*.sdk"))
            if len(sdks) != 1:
                raise RuntimeError("Darwin SDK archive must contain one top-level *.sdk")
            sdk = root / "sdk" / sdks[0].name
            res = root / "swift"
            resource = stage / "swift"
            resource.mkdir()
            # Keep the Linux compiler's Clang headers/shims, not its Linux overlays.
            target = json.loads(subprocess.check_output([swift, "-print-target-info"], text=True))
            host_res = Path(target["paths"]["runtimeResourcePath"])
            for entry in host_res.iterdir():
                if entry.name not in EXCLUDED:
                    (resource / entry.name).symlink_to(entry)
            darwin = sdk / "usr/lib/swift"
            for entry in (sdks[0] / "usr/lib/swift").iterdir():
                link = resource / entry.name
                if os.path.lexists(link):
                    link.unlink()
                link.symlink_to(darwin / entry.name)
            bundle = stage / "darwin-arm64.artifactbundle"
            bundle.mkdir()
            def write(name, data):
                (bundle / name).write_text(json.dumps(data, indent=2) + "\n")
            write("info.json", {
                "schemaVersion": "1.0",
                "artifacts": {"darwin-arm64": {"type": "swiftSDK", "version": "1.0",
                    "variants": [{"path": ".", "supportedTriples": ["x86_64-unknown-linux-gnu"]}]}},
            })
            write("swift-sdk.json", {
                "schemaVersion": "4.0",
                "targetTriples": {"arm64-apple-macosx15.0": {
                    "sdkRootPath": str(sdk), "toolsetPaths": ["toolset.json"],
                }},
            })
            librarian = shutil.which("llvm-libtool-darwin")
            if not librarian:
                raise RuntimeError("Darwin librarian llvm-libtool-darwin is missing")
            write("toolset.json", {
                "schemaVersion": "1.0",
                "swiftCompiler": {"path": swift, "extraCLIOptions": [
                    "-resource-dir", str(res), "-I", str(res / "shims"), "-use-ld=lld",
                    "-Xclang-linker", "-isysroot", "-Xclang-linker", str(sdk),
                    "-module-cache-path", str(module_cache),
                ]},
                "cCompiler": {"path": shutil.which("clang"), "extraCLIOptions": ["-isysroot", str(sdk)]},
                "cxxCompiler": {"path": shutil.which("clang++"), "extraCLIOptions": [
                    "-isysroot", str(sdk), "-isystem", str(sdk / "usr/include/c++/v1")
                ]},
                "librarian": {"path": librarian},
            })
            module_cache.mkdir(parents=True, exist_ok=True)
            # The marker moves with the tree, so no observer can see a partial install.
            (stage / ".ready").touch()
            stage.rename(root)
        finally:
            if stage.exists():
                shutil.rmtree(stage)


if __name__ == "__main__":
    import sys
    install(Path(sys.argv[1]), sys.argv[2])
