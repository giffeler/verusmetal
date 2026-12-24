# VerusMetal

VerusMetal is an experimental VerusCoin miner for Apple Silicon Macs. It runs in
Terminal and uses Metal for nonce search. The CPU prepares each job, verifies
every candidate independently and submits valid shares to your Stratum pool.

**Upgrade to 0.3.0 for version 9 pool jobs.** The miner selects VerusHash v2.3
for solution version 9 and v2.2 for versions 4–8. Earlier builds reject version
9 and repeatedly reconnect. You can keep your existing pool configuration.

## Download and try it

The [VerusMetal download](https://ios.gekko.de/apps/verusmetal/download) contains
one Developer ID signed, Apple-notarized arm64 executable with an embedded Metal
library. You need macOS 27 or later. Extract the ZIP and open Terminal in the
extracted folder.

[SHA-256 checksum](https://ios.gekko.de/apps/verusmetal/verusmetal-macos-arm64-2026-12-24-notarized.zip.sha256) ·
[Release notes](Docs/releases/2026-12-24.md) · [Project page](https://ios.gekko.de/verusmetal)

```sh
./verusmetal devices
./verusmetal mine --help
./verusmetal mine --pool stratum+tls://HOST:PORT \
  --wallet YOUR_VERUS_TRANSPARENT_ADDRESS \
  --duration 180 --stop-after-shares 2 --stats-file session.jsonl
```

Replace the endpoint with your pool’s TLS address and port. Use only a **public
receiving address**. Never provide a wallet seed or private key. The example
stops after three minutes or two accepted shares, whichever comes first.
Ctrl-C stops the miner early. A short run can finish without finding a share.
Check the accepted and rejected counts in Terminal or the pool replies in
`session.jsonl`. Mining keeps the GPU busy and increases power use.

## Requirements and build

- Apple Silicon Mac running macOS 27 or later.
- Xcode 27 with the Metal compiler and Swift 6.4, selected with `xcode-select`
  or an explicit `DEVELOPER_DIR`. If Xcode reports a missing Metal Toolchain,
  run `xcodebuild -downloadComponent MetalToolchain`.
- XcodeGen on `PATH`; Python 3 for integration tests and research tools.

Run all commands from the repository root:

```sh
make miner
./build/miner/Build/Products/Release/verusmetal devices
./build/miner/Build/Products/Release/verusmetal verify --fixtures tests/v22-vectors.json
./build/miner/Build/Products/Release/verusmetal verify --fixtures tests/v23-vectors.json
```

`project.yml` generates `VerusMetal.xcodeproj`; generated projects and build
outputs are ignored by Git. The Release executable embeds its Metal library and
can run without a sibling `.metallib`. It is not a signed/notarized distribution.

## Standalone executable

```sh
make standalone
```

This places the Release executable at `Distribution/verusmetal` and writes
`Distribution/verusmetal.sha256`. Copy the executable to any directory on the
supported Mac. Mining needs no external `.metal`, `.metallib`, configuration file
or project sources when all settings are supplied as arguments. The operating
system's Metal and Swift libraries are still required; Xcode is needed to build,
not to run the executable. This local build is not Developer ID signed or notarized.

Use `caffeinate -i ./verusmetal mine ...` to prevent idle system sleep during a
longer run. See the [command-line reference](Docs/CLI.md) for all options.

## Mining

To use the tested **plaintext TCP** LuckPool endpoint, create a local configuration
only if you do not already have one.

```sh
cp -n Config/luckpool-tcp.example.json Config/luckpool-tcp.local.json
```

Replace `YOUR_VERUS_TRANSPARENT_ADDRESS` in that file with your address. No rig
name is sent unless you set `--worker NAME` or `worker` in the configuration.
If your pool requires a password, `VERUSMETAL_POOL_PASSWORD` keeps it out of
command arguments. The optional `--password VALUE` takes precedence.
This endpoint uses plaintext TCP, explicitly selected by its
`stratum+tcp://` scheme. Local configuration files are ignored by Git.

```sh
./build/miner/Build/Products/Release/verusmetal mine \
  --config Config/luckpool-tcp.local.json \
  --stats-file build/mining.jsonl
```

Use Ctrl-C or SIGTERM to stop. Add `--duration 180 --stop-after-shares 2` for a
bounded test; it stops at the time limit or after two accepted shares, whichever
comes first. The default batch is 32,768 hashes (`--batch-nonces`); `--batch` remains
a compatibility alias. Supply only one of these option names. The cached GPU path
uses approximately 257.13 MiB of buffers at this default (256 MiB for sparse key
writes), plus 8 KiB of threadgroup masks per group. It uploads one 8,896-byte
prepared state per job/prefix and resets mutation masks for every dispatch.

See [validation](Docs/VALIDATION.md) for version-specific checks, independent
fixture provenance and pool tests. The [cache study](Docs/research/KEY-CACHING.md)
and [long-run report](Docs/research/LONG-RUN-2026-09-29.md) describe earlier v2.2
workloads.

For another pool, copy `Config/example.json` to `Config/local.json` and fill in
its endpoint and your address. `make mine` builds and uses `Config/local.json`.
Edit existing local files rather than overwriting them. CLI options override
corresponding configuration fields. Password defaults to `x`; override with
`VERUSMETAL_POOL_PASSWORD` if required by the pool.

TLS endpoints use `stratum+ssl://` or `stratum+tls://` and macOS certificate
validation. There is no automatic fallback to plaintext. The certificate on
LuckPool port 3958 was expired when checked on 2026-12-24; the successful test used
port 3956. Certificate failures remain fatal to that connection.

The miner supports job changes, GPU nonce search, CPU share verification, submission
and reconnection with bounded backoff. Supported layouts and operational limits
are described in [protocol notes](Docs/PROTOCOL.md).

## Verification and monitoring

```sh
make test-miner         # Swift Testing, 228 independent vectors, Metal validation
make integration-miner # CLI, synthetic local pool, reconnect and status API checks
make sanitize-v22      # CPU AddressSanitizer and UndefinedBehaviorSanitizer
```

For scripts, `devices --json` returns device information and
`benchmark --duration 10 --batch-nonces 32768 --json` returns measured rates in
hashes per second. The benchmark defaults to v2.3. Use `--hash-version 2.2`
for a legacy comparison. Use `--version` to print the CLI version and `COMMAND --help`
for command-specific usage.

These checks do not contact an external mining pool. CPU/GPU agreement alone is
not an independent oracle; reference-vector provenance is recorded with the
fixtures. See the [development guide](Docs/DEVELOPMENT.md).

`--stats-file PATH` writes session-tagged JSONL events, with performance snapshots
at startup, shutdown and every 30 seconds (`--telemetry-interval SECONDS`). Events
include the CLI version, job solution and hash versions, millisecond timestamps,
monotonic timing, share targets and response times.
Existing logs are appended without rewriting older sessions.
[Telemetry fields and interpretation](Docs/TELEMETRY.md).

`--stats-interval SECONDS`
controls terminal updates. In an interactive terminal, status refreshes in place
on one line and adapts to the available width. Redirected output uses plain lines.
Accepted shares update the counters and JSONL log without a separate terminal
message. Rejections and connection diagnostics remain visible, and shutdown ends
the status line with a newline. `--api-bind 127.0.0.1:4079` enables a loopback-only API
with `/v1/status`, `/v1/devices`, `/metrics` and `/healthz`. Status includes hash
rates, share counters, reconnects and thermal state. Health describes process
state; pool acknowledgements establish share acceptance. Unacknowledged shares
remain unresolved rather than being counted as accepted.

## Repository

| Path | Purpose |
| --- | --- |
| `Sources/VerusMetalCore` | Transport, jobs, GPU search and telemetry |
| `Sources/verusmetal` | CLI and mining lifecycle |
| `src/v22` | Shared v2.2/v2.3 core, CPU verifier and standalone v2.2 benchmark |
| `tests` | Independent vectors, unit tests and local pool integration |
| `Docs` | Validation, protocol and development documentation |
| `Docs/research`, `experiments`, `tools` | Historical experiments and reproduction tools |
| `Config` | Public examples and ignored local settings |
| `vendor` | License notices and infrastructure provenance |

The [research index](Docs/research/README.md) covers Haraka screening, register
pressure, instruction optimization and parallelism. Historical hash rates refer
to their stated workloads and must not be compared directly with mining rates.

See [contributing](Docs/CONTRIBUTING.md) for change validation and bug reports, and
the [publication review](Docs/PUBLIC-REVIEW.md) for the reviewed source and history.

GPLv3: [LICENSE](LICENSE). The separate Haraka screening reference carries its
[MIT notice](vendor/HARAKA-LICENSE); it is not linked into the miner.
