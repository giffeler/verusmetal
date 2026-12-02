# iOS application target

This target is a native SwiftUI iPhone application. It reuses the VerusHash
v2.2 CPU verifier, Metal kernels, Stratum client and job decoder from
\`VerusMetalCoreIOS\`.

## iPhone interface

The app is organized into three touch-first tabs:

- **Overview:** session state, separate CPU/GPU hashrates, accepted/rejected
  shares, device information, thermal state and the device self-test.
- **Mining:** pool endpoint, transparent wallet address, pool password,
  current session details, and a large start/stop control.
- **Settings:** CPU worker count and GPU batch size, persisted between launches.

Inputs disable autocorrection and capitalization where appropriate. The pool
field uses the URL keyboard, wallet input uses an ASCII keyboard, and the form
supports interactive keyboard dismissal and a Done control. Settings are locked
while mining is active so the worker layout cannot change mid-job.

## CPU/GPU scheduling

The app allows GPU-only mode or a configurable number of CPU worker threads.
The maximum exposed setting is conservatively capped at four and at one less
than the device's reported active logical processor count. iOS does not let an
ordinary app pin a worker to a specific physical core; the setting controls
concurrent worker threads, not hardware-core affinity.

For a selected CPU worker count N, each CPU worker searches one nonce residue
class from 0 through N-1, and the GPU searches residue class N, all with stride
N+1. This partitions the nonce space without overlap for the current job.
GPU-found candidates are independently re-hashed by the CPU before submission;
CPU-found candidates are checked against the job target before submission.

The GPU batch picker offers 128, 256, 512 and 1024. On compact iPhones, begin
with 128 or 256; larger batches reserve more scratch memory and may increase
thermal pressure. CPU and GPU rates are reported separately.

## Lifecycle and safety

The app stops mining when iOS backgrounds it and when the thermal state reaches
serious or critical. It keeps the display awake only while a session is active.
Mining is foreground-only; no unrestricted background GPU operation is claimed.

## Build

Build without signing:

\`\`\`sh
xcodegen generate
xcodebuild -project VerusMetal.xcodeproj -scheme VerusMetalIOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
\`\`\`

The on-device self-test compares CPU reference digests against the cached,
full-input and cached nonce-overlay Metal paths. A successful build or self-test
does not establish real pool mining: device runtime, Stratum behavior, sustained
thermal performance and accepted shares still require validation on hardware.
