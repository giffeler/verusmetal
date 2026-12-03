# iOS application target

This target is a native SwiftUI iPhone application targeting iOS 17 and later. It reuses the VerusHash
v2.2 CPU verifier, Metal kernels, Stratum client and job decoder from
\`VerusMetalCoreIOS\`.

## iPhone interface

The layout uses adaptive SwiftUI sizing rather than fixed device dimensions. The
Overview metric grid adapts its column count to the available width, while the
Overview scroll view and Settings/Mining forms respect safe areas, compact
heights, and the on-screen keyboard. Text remains eligible for Dynamic Type
scaling instead of being globally forced to a fixed size.

The Appearance setting supports System, Light and Dark. The selected theme is
persisted between launches; system materials and semantic foreground/background
colors adapt across the dashboard, forms, status labels and settings.

The app is organized into three touch-first tabs:

- **Overview:** session state, separate CPU/GPU hashrates, accepted/rejected
  shares, device information, thermal state and the device self-test.
- **Mining:** pool endpoint, transparent wallet address, pool password,
  current session details, and a large start/stop control.
- **Settings:** Eco / Normal / Balanced / Maximum Performance / Custom profiles, appearance selection, advanced CPU worker limits, GPU dispatch batch size and detected hardware capabilities, persisted between launches.

The pool endpoint is blank by default. Prefer `stratum+tls://` when the pool
supports TLS; `stratum+tcp://` is accepted only when explicitly entered and is
unencrypted. The app does not silently fall back from TLS to plaintext.

Inputs disable autocorrection and capitalization where appropriate. The pool
field uses the URL keyboard, wallet input uses an ASCII keyboard, and the form
supports interactive keyboard dismissal and a Done control. Settings are locked
while mining or shutting down so the worker layout cannot change mid-job.

## CPU/GPU scheduling

The app allows GPU-only mode or a configurable number of CPU worker threads.
The maximum exposed setting is derived from the currently active processor
count, capped by the total processor count, and reserves one active processor
for iOS and UI scheduling. The app does not pin threads to physical cores because iOS does not expose
supported core-affinity controls; the setting controls concurrent worker
threads, not hardware-core affinity.

For a selected CPU worker count N, each CPU worker searches one nonce residue
class from 0 through N-1, and the GPU searches residue class N, all with stride
N+1. This partitions the nonce space without overlap for the current job.
GPU-found candidates are independently re-hashed by the CPU before submission;
CPU-found candidates are checked against the job target before submission.

All workers rendezvous through a job-generation barrier. After a Stratum job
change, no worker begins hashing the new generation until every configured CPU
worker and the Metal worker has reached that generation boundary. CPU workers
check for a new generation every 64 hashes (or every hash while throttled), so
they avoid taking the coordinator lock and broadcasting on every nonce.
Candidates from an old generation are treated as stale and are not submitted.

An unexpected worker exit stops the whole session rather than silently leaving
that worker's nonce residue class unsearched. Final session telemetry is written
only after every worker has exited and flushed its local counters. The UI blocks
a new session until that shutdown is complete.

## Share accounting and diagnostics

Hashrate is only a throughput measurement. It is not evidence that a valid
share was found, submitted, or accepted. The dashboard separates pool-accepted,
pool-rejected, pending-response, and stale-candidate counts. The accepted
counter changes only after the Stratum server replies with an explicit
successful result for that share. Pending replies are tracked independently.
If a connection closes before a response arrives, those shares move to
"abandoned"; they are not mislabeled as rejected or accepted.

Each session writes a JSON Lines event log in the app's Documents/MiningLogs
directory. The app keeps the four most recent session logs and removes older
logs when a new session starts. Wallet addresses and pool passwords are not
written to event fields.

The GPU batch picker offers 128, 256, 512 and 1024. Eco selects 128 and disables CPU worker threads; Normal selects 256 and at most one CPU worker; Balanced selects 512 and about half of the device-derived CPU worker budget; Maximum Performance selects 1024 and the full permitted CPU worker budget. Custom preserves manual settings. Manual edits switch the profile to Custom. On compact iPhones, begin with 128 or 256; larger batches reserve more scratch memory and may increase thermal pressure. CPU and GPU rates are reported separately.

## Memory and hot-loop optimization

Each CPU worker owns one prepared hash state, one scratch area and one 32-byte
output area (about 17.8 KiB of native buffers, plus its bounded job-input copy).
The normal nonce loop compares the digest directly in that output buffer; it
creates a Swift digest array only when a candidate meets the pool target.
The non-cached C++ fallback uses a bounded 4 KiB stack buffer instead of
allocating a heap vector for every nonce. CPU counters are published in batches
rather than taking the statistics lock for every hash.

For the standard Verus job's cached nonce-overlay path, the GPU scratch buffer
is 8 KiB per dispatched nonce: about 2 MiB at batch 256 and 8 MiB at batch
1024, plus small output, match and prepared-state buffers. These are bounded
Metal shared-memory allocations, not a measurement of the app's total resident
memory. The batch selector is the main memory/performance tradeoff; larger
batches do more work per dispatch but reserve more memory and can increase heat.

## Lifecycle and safety

The app stops mining when iOS backgrounds it and when the thermal state reaches
serious or critical. It keeps the display awake only while a session is active.
Settings display the hardware model identifier, logical processor count, Metal GPU name, maximum 1D threadgroup width, recommended GPU working set, battery level/state, Low Power Mode and thermal pressure. iOS does not expose a reliable public GPU-core count, so the app shows Metal threadgroup capacity and one GPU search worker instead of inventing a core count. At fair thermal pressure or Low Power Mode, the runtime reduces CPU throughput and GPU batch size; CPU workers still advance their assigned nonce ranges so throttling does not create coverage gaps. At serious or critical thermal pressure, the session stops.
These are telemetry indicators; the app does not claim a guaranteed battery
runtime or attempt to override iOS power management. Mining is foreground-only;
no unrestricted background GPU operation is claimed.

## Interface validation

The iOS UI-test target checks tab navigation, mining input accessibility,
appearance selection and a return to the live overview. CI runs this smoke test
on an available iPhone simulator. This is automated simulator coverage, not a
substitute for final touch, thermal and long-duration mining checks on physical
iPhone models.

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
