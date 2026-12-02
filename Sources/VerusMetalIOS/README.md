# iOS application target

This target is a native SwiftUI iOS application. It reuses the VerusHash v2.2
CPU verifier, Metal kernels, Stratum client and job decoder from
`VerusMetalCoreIOS`.

The initial iPhone profile uses a 512-nonce GPU batch. The cached GPU workspace
therefore reserves approximately 4 MiB, rather than the macOS CLI's default
256 MiB workspace. The app stops mining when iOS backgrounds it; this target
does not claim unrestricted background GPU execution.

The iPhone profile runs one conservative CPU nonce-search worker alongside
the Metal GPU worker. The CPU searches even nonce values and the GPU searches
odd nonce values for each job generation, so their search ranges do not overlap.
GPU-found candidates are independently verified by the CPU before submission;
CPU-found candidates are checked against the share target before submission.
The app reports GPU and CPU rates separately. This hybrid path is newly added
and still requires on-device correctness, throughput and thermal validation.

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
