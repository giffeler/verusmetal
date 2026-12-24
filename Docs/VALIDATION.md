# Miner validation

## VerusMetal 0.3.0 on Apple M4, 24 December 2026

The previous notarized 0.2.3 archive was verified against its published SHA-256
before a 120-second LuckPool run. The pool authorized the worker, then sent
solution version 9. The old decoder rejected that version, reconnected seven
times and completed no work. The replacement selects VerusHash v2.3 for these
jobs. In a four-minute development run the miner processed 13 jobs and the pool
accepted all five submissions. See the [release record](releases/2026-12-24.md) for the
separate test of the signed archive. All three raw logs remain local.

| Session | Raw JSONL SHA-256 |
| --- | --- |
| 0.2.3 comparison | `1d333cc0c64be7776206f13d48c9e16f3887bbb62dd2921ed30787672bd11559` |
| 0.3.0 development | `fd1b63f2b27475403324de4eafe326feb2bcbcdf57ade8de41074aea991c5d54` |
| 0.3.0 signed archive | `1d118b909df6b89be85d27aa70a086f4f2dc8d72319abf7e55c0ddc4f329844a` |

### Independent fixtures

The [v2.3 corpus](../tests/v23-vectors.json) contains 80 raw digest vectors from
the [VerusCoin reference](https://github.com/VerusCoin/VerusCoin/tree/5c7db9293eb0d141931707a785d77efddf066f63/src/crypto).
An isolated portable reference build used upstream Haraka, Verus CLHash and
`CVerusHashV2` without node or pool code. It first reproduced all 148 existing
[v2.2 vectors](../tests/v22-vectors.json) with solution version 8. No reference
implementation is linked into VerusMetal.

To reproduce the new digests, initialize `CVerusHashV2` and construct a fresh
hasher with solution version 9 for each hex-decoded input. Force key generation
on the first zero seed by setting the cached seed to all ones before each case.
Call `Write` and `Finalize2b` and compare the raw 32 output bytes in order.
The first 76 inputs are ascending bytes modulo 256 of lengths 0–64, 79, 95,
96, 127, 128, 255, 256, 1,024, 1,472, 1,487 and 4,096. The final four use the
normalized synthetic PBaaS job in `testVersion9JobAndHashSwitch` with prefix
`01020304` and nonces 0, 1, `0x0102030405060708` and `UInt64.max`.

### Regression coverage

- Swift Testing ran 21 tests in Debug, Profile and Release with testability enabled.
  The separately packaged Release executable uses production settings.
- Both fixture files passed full and prepared CPU hashing and Metal search with
  shader validation. Additional tests cover changing versions without changing
  the cached input, partial threadgroups, full-block fallback, prefixes 1–14,
  malformed descriptors and rejection of unsupported versions.
- The loopback pool checked version 9 and legacy submissions, reconnect, target
  replacement, credentials, quiet mode, terminal output, JSONL and the local API.
  With a 14-byte prefix, two distinct inputs used 256 nonces each. An intervening
  target update did not repeat the search. With 1,024 unanswered submissions,
  the miner honored the three-second deadline and reported all of them unresolved.
- ASan and UBSan passed both corpora and 21,000 additional cached nonce
  comparisons per algorithm. The v2.2 standalone validation, 8,192 primitive
  cases and 512 directed overlay cases also passed.

The historical reports below describe earlier v2.2 builds and workloads.

## Initial validation, September 2026

Local platform: Apple M4, macOS 27.0 (26A428), Xcode 27.0 (27A266a), Swift 6.4.

- Independent corpus: 148 known-answer digests through the CPU backend and the
  new embedded Metal search kernel, with shader validation enabled.
- GPU checks: partial groups through 129 threads, buffer reuse, full 64-bit nonce
  values, nonce-space bounds, little-endian digest comparison and target equality.
- Protocol checks: solution version/length validation, PBaaS canonical hash view,
  original solution preservation for submission, subscription parsing, malformed
  inputs, address checksum and endpoint parsing.
- Lifecycle checks: stale-work rejection, CPU/GPU candidate mismatch rejection,
  cancellation of scheduled reconnects, nonce exhaustion and strict CLI parsing.
- Local integration: two CPU-verified accepted test shares across a disconnect,
  with new subscription prefix, job replacement, PBaaS and legacy solution jobs.
  These are synthetic local accepts, not real-pool acceptance.

The first implementation supports block version 0x00010004, a 1,344-byte solution,
solution versions 4–8 and the nine-field Equihash-style notify layout. Unsupported
layouts fail closed. PBaaS jobs require reserved chain commitments and at least
15 bytes of free solution space. Latest-job policy discards previous work even
when `clean_jobs` is false.

## Cached hashing validation (2026-09-28)

The miner prepares the absorbed seed, FillExtra tail and 552-vector pristine key
once per job/prefix. GPU threads patch nonce bytes and perform the existing mix
and keyed finalization through a mutation overlay. `hash()` remains the full
reference composition of preparation and nonce finalization. Candidate submission
still uses the complete CPU reference hash, independently of cached state.

- All 148 independent vectors pass full CPU, cached CPU, full GPU and cached GPU
  paths. The CLI `verify` includes cached CPU/GPU checks.
- Random nonce ranges and prefixes 1–14 pass for PBaaS solution versions 7 and 8,
  including same-generation input/prefix changes, repeated dispatches, changed
  strides and partial groups. Full-block nonce overlap selects the full path.
- 21,000 CPU cached/full nonce comparisons, repeated independent vectors and
  fallback checks pass ASan/UBSan.
- 8,192 Metal product/AES cases pass against the frozen ARM PMULL/AES oracle.
  512 directed mix cases compare every final workspace vector and the reduced
  result against the frozen core, including aliased stores and two overlay resets.
- `make test-miner`, `make integration-miner`, `make sanitize-v22`,
  `make validate-v22` and `make test-cache-v22` pass. Metal shader validation
  and guard bytes cover the GPU primitive and overlay checks.
- Optimized AIR contains no application helper calls in either mining kernel.

The default batch is now 32,768. Paired, interleaved runs in both argument orders
measure approximately 2.23x end-to-end improvement at equal batch size; separate
GPU durations and an identical-source control are retained in the
[cache report](research/KEY-CACHING.md). These are bounded local measurements,
not sustained or pool-accepted rates. No new live-pool test was run as part of
that implementation study; the later maintainer-recorded run is documented below.
CPU/hybrid mining remains excluded at the maintainer's request.

## Sustained pool operation (2026-09-28–29)

The maintainer supplied `Distribution/verusmetal5.jsonl` from the updated miner.
Analysis of the completed session found:

- Apple M4, batch 32,768; 8 h 06 min 02.48 s, from 19:24:24 UTC on 28 September
  to 03:30:26 UTC on 29 September (21:24–05:30 CEST).
- 99,589,652,480 completed hashes in 3,039,235 full batches.
- Effective / active-command / GPU-time rates: **3.415 / 3.430 / 3.539 MH/s**.
- 1,378 CPU-verified submissions: **1,376 accepted, two rejected, zero unresolved**
  (99.855% acceptance). Both code-21 rejections followed clean job changes during
  the submission/response interval, consistent with shares becoming obsolete in
  transit. The sanitized messages do not prove the exact server-side cause.
- One peer connection reset; a new authorized job arrived about 1.3 seconds later.
- All 973 thermal-state samples nominal, Low Power Mode off. No progressive
  rate decline: approximately 3.392 MH/s in the first hour and 3.450 in the last.
- Interval totals match final counters; every submission has a matching response.

This adds sustained operation and pool-acceptance evidence for the updated miner
identified by the maintainer. The log has no binary version/hash, pool endpoint,
temperature, frequency or power measurements. It cannot identify the exact
release artifact or establish energy efficiency or performance on other hardware.
The raw log remains local and unchanged; its SHA-256 and derived summary are
recorded in the [full report](research/LONG-RUN-2026-09-29.md).

## Initial live plaintext pool validation (2026-09-27)

On 2026-09-27, the explicitly selected `stratum+tcp://eu.luckpool.net:3956`
endpoint authorized worker `m4`, delivered jobs and job changes, and accepted
two GPU-found, CPU-verified shares. The test stopped automatically after the
second acknowledgement.

- Duration: approximately 115 seconds, 07:55:06–07:57:01 UTC.
- Nonces searched: 118,665,216.
- Submitted / accepted / rejected / unresolved: 2 / 2 / 0 / 0.
- Effective throughput, including session overhead: 1.038 MH/s.
- Locally discarded stale candidates: 0.
- Session ID: `0C277DC0-B112-4AA0-8BE4-DE2959FC6BBD`.

This confirms real-pool share acceptance for the observed workload. It does not
establish long-term stability or sustained throughput. Reconnection remains
covered by the local integration test, not this uninterrupted successful run.

The first live attempts exposed two decoder assumptions: solution version 8
was rejected, and the PBaaS extra-payload length was treated as free space.
Both were corrected without changing the hash primitives. Regression coverage
now includes version-8 GPU/CPU agreement, padded payloads, rejection of unknown
versions, and rejection of payloads overlapping the nonce tail. All 12 XCTest
tests pass, including the existing 148 independent reference vectors and Metal
validation. The local integration test also passes with a version-8 job.
See [protocol references](PROTOCOL.md).

The additional ignored configuration is `Config/luckpool-tcp.local.json`.
`Config/local.json` retains the separately selected TLS endpoint. No fallback
or TLS verification bypass was introduced.

Raw records retained locally (not included in a fresh checkout):

- `build/setup/luckpool-tcp-ready-events.jsonl`
- `build/setup/luckpool-tcp-ready-live.log`
- `build/setup/tests-tcp.log`
- `build/setup/integration-tcp.log`
- `build/setup/luckpool-tcp-validation.json`

The successful session is also preserved unchanged in Git:
[events](../experiments/mining/2026-09-27-luckpool/events.jsonl),
[terminal log](../experiments/mining/2026-09-27-luckpool/run.log), and
[summary with source/binary fingerprints](../experiments/mining/2026-09-27-luckpool/summary.json).
These are historical records; their fingerprints describe the tested build.
Local configuration files are not distributed. Use the public configuration
examples described in the [README](../README.md).

## Earlier TLS limitation

On 2026-09-27, `eu.luckpool.net:3958` returned a certificate valid from 2022-10-20
to 2023-01-18. The bounded CLI test failed in Network.framework with error -9814,
`chain had an expired cert`; it completed zero hashes and submitted no shares.
`verus.farm:9998` had also returned an expired certificate (2021-07-29).
`pool.verus.farm` did not resolve. TLS verification remains enabled.

Earlier records and the original implementation validation are retained in
`build/setup/validation.json`; they describe the state before the TCP test.
