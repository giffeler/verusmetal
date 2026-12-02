# iOS application target

This target is a native SwiftUI iOS application. It reuses the VerusHash v2.2
CPU verifier, Metal kernels, Stratum client and job decoder from
`VerusMetalCoreIOS`.

The initial iPhone profile uses a 512-nonce GPU batch. The cached GPU workspace
therefore reserves approximately 4 MiB, rather than the macOS CLI's default
256 MiB workspace. The app stops mining when iOS backgrounds it; this target
does not claim unrestricted background GPU execution.

The current mining path performs GPU nonce search and CPU verification of
candidate shares. Parallel CPU nonce search is not yet enabled.

Build without signing:

```sh
xcodegen generate
xcodebuild -project VerusMetal.xcodeproj -scheme VerusMetalIOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

A successful compile is not a device-runtime validation. Metal correctness,
memory pressure, thermal behavior, Stratum integration and accepted pool
shares must be checked separately on supported hardware.

Before configuring a pool, use **Run GPU self-test** in the app. It compares a
deterministic CPU digest with one Metal dispatch on the current device. Mining
stops automatically if iOS reports serious or critical thermal pressure.
