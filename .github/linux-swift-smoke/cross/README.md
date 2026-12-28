# Optional real-SDK resident acceptance fixture

GitHub Actions uses only `test_darwin.py`'s synthetic SDK, never an Apple SDK.
With the curried SDK available, use the canonical linux-swift tool to run:

```sh
SWIFT_CROSS_DARWIN=macos swift build --package-path .github/linux-swift-smoke/cross --jobs 4 --swift-sdk darwin-arm64 --disable-keychain
swift test --package-path .github/linux-swift-smoke/cross --disable-keychain
```

Repeat in a subsequent tool call. The Darwin `.ready` marker and module cache
must survive; the second Darwin build should do no compilation or SDK fetching.
The portable test must not initialize the Darwin SDK in a fresh container.
