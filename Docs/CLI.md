# Command-line reference

Run `verusmetal --help` for a summary, `verusmetal COMMAND --help` (or `-h`) for
command-specific usage, and `verusmetal --version` for the CLI version. Commands
use long options with a separate value: `--duration 10`, not `--duration=10`.
Unknown options, duplicate options, missing values and values supplied to flags
are errors. Global `--quiet`, before or after any command, suppresses all stdout
and stderr, including help, JSON and errors. Exit codes, JSONL files and the
loopback API are unchanged. Success exits with status 0; argument or runtime errors exit with
status 2 and write diagnostics to standard error.

## Devices

```sh
verusmetal devices
verusmetal devices --json
```

Lists available Metal devices. JSON is an array with `name`, `unifiedMemory` and
`recommendedWorkingSetBytes`. An empty array means no Metal device was found.
Mining uses the system default Metal device; there is no device-selection option.

## Benchmark

```sh
verusmetal benchmark --duration 10 --batch-nonces 32768 --json
```

Measures VerusHash v2.3 by default on a synthetic 1,487-byte input.
Use `--hash-version 2.2` for comparisons with older releases. This option only
applies to offline benchmarks. During mining, each pool job determines the algorithm.

The benchmark uses the same job preparation and GPU search as mining, with
the nonce wholly in the final 15-byte tail. The timed loop begins after at
least 0.75 seconds of warmup. Any dispatch in progress finishes before the
duration limit takes effect.

| Option | Default | Accepted values |
| --- | --- | --- |
| `--hash-version VERSION` | `2.3` | `2.2` or `2.3` |
| `--duration SECONDS` | `10` | Integers from 1 to 3,600 |
| `--batch-nonces N` | `32768` | Integers from 1 to 32,768 |
| `--batch N` | Same setting | Compatibility alias; do not combine with `--batch-nonces` |
| `--json` | Off | Flag; writes one JSON object instead of text |

Text reports MH/s. JSON schema version 1 reports rates in **hashes per second**:

| Field | Meaning |
| --- | --- |
| `schemaVersion`, `version`, `device` | Report format, CLI version and device name |
| `hashVersion` | VerusHash algorithm as a string, independent of the CLI version |
| `batchNonces`, `requestedDurationSeconds` | Requested workload settings |
| `durationSeconds` | Measured loop duration, excluding warmup |
| `nonces`, `dispatches` | Completed work in the timed loop |
| `gpuSeconds` | Sum of Metal command GPU durations |
| `commandWallSeconds` | Sum of command encode/submit/wait durations |
| `gpuHashrate` | Nonces divided by GPU duration |
| `averageHashrate` | Nonces divided by command wall duration |
| `effectiveHashrate` | Nonces divided by complete loop duration |

These are local synthetic measurements, not pool share rates. Compare settings
under similar thermal and power conditions using alternating repeated runs.

## Verify

```sh
verusmetal verify --fixtures tests/v22-vectors.json
verusmetal verify --fixtures tests/v23-vectors.json
```

Checks the independent reference digests on both CPU and GPU with Metal shader
validation enabled. Each file must specify `algorithm` as `VerusHash v2.2` or
`VerusHash v2.3` and contain a nonempty `vectors` array. The source checkout
includes the files. The standalone executable requires an external fixture path.

## Mine

```sh
verusmetal mine --config Config/local.json --batch-nonces 32768 \
  --stats-file build/mining.jsonl
```

Alternatively, provide `--pool URL --wallet ADDRESS`. Configuration JSON contains
required `pool` and `wallet` strings and an optional `worker` string. CLI values
override the matching fields. Other settings are CLI options only.

Pass the bare address to `--wallet` and an optional rig name to `--worker`.
Without a CLI or configured worker, VerusMetal sends only `WALLET`, with no dot
or default name. With a worker it sends `WALLET.WORKER` in both authorization and
share submission,
matching [LuckPool's documented format](https://luckpool.net/verus/connect.html).
The name shown on a pool website also depends on its server and display logic.

| Option | Default | Accepted values or behavior |
| --- | --- | --- |
| `--config PATH` | None | Read pool, wallet and optional worker from JSON |
| `--pool URL` | Configured pool | `stratum+ssl://`, `stratum+tls://` or explicitly selected `stratum+tcp://`; host and port required |
| `--wallet ADDRESS` | Configured wallet | Valid Verus transparent address |
| `--worker NAME` | Configured worker or none | Optional; 1–64 ASCII letters or digits |
| `--password VALUE` | Environment or `x` | Overrides `VERUSMETAL_POOL_PASSWORD` |
| `--batch-nonces N` | `32768` | 1–32,768 nonces per dispatch |
| `--batch N` | Same setting | Compatibility alias; do not supply both names |
| `--duration SECONDS` | Unlimited | Integer from 1 to 604,800 |
| `--stop-after-shares N` | Unlimited | Integer from 1 to 1,000,000 accepted shares |
| `--stats-file PATH` | Disabled | Append session-tagged JSONL; parent directory must exist |
| `--stats-interval SECONDS` | `10` | Maximum statistics interval, 1–3,600 seconds |
| `--telemetry-interval SECONDS` | `30` | JSONL snapshots every 1–3,600 seconds |
| `--api-bind ADDRESS:PORT` | Disabled | IPv4 loopback only; for example `127.0.0.1:4079` |

Startup reports GPU preparation, pool connection, subscription, worker authorization
and waiting for the first job as they happen. Terminal wait times refresh every
second, independently of `--stats-interval`; redirected output records each phase
once without cursor control. After an authorized job arrives, `Starting GPU search...` remains visible until
a completed-work sample is available. The first rate appears after about one second
of mining; subsequent delays double (2, 4, 8, 16, ... seconds) up to
`--stats-interval`. Each reconnect restarts this sequence. An in-flight GPU command
or share submission can delay a refresh. Reconnects show the retry delay and subsequent connection phases.

The first duration or accepted-share limit ends the session. The miner rechecks
limits between candidates and while waiting for submission capacity. In-flight
GPU work finishes first. Ctrl-C or SIGTERM also stops mining. The CPU verifies
each GPU candidate before submission.

Password precedence is `--password VALUE`, then `VERUSMETAL_POOL_PASSWORD`, then
`x`. There is no password field in configuration JSON. Passwords are not printed
or written to telemetry. CLI values may appear in shell history and process
arguments; use the environment fallback if that matters for your pool password.
Keep local settings under `Config/`; Git ignores JSON files there except explicit
example files. Public examples use wallet placeholders. Never provide private
keys or seed phrases: the miner only needs a public receiving address.

TLS uses system certificate validation; a failed TLS connection never switches
automatically to plaintext. The status API is opt-in and loopback-only. See
[protocol](PROTOCOL.md) and [telemetry](TELEMETRY.md) for their contracts.

## Execution limits

The current solver uses one synchronous GPU command at a time, a fixed
128-thread group and the cached nonce kernel. At the default batch of 32,768,
explicit GPU buffers occupy 269,624,032 bytes (257.134 MiB): 256 MiB of sparse
per-nonce key-write slots, 1 MiB of digests, 128 KiB of candidate flags, an
8,896-byte prepared key/seed state and a 32-byte target. Threadgroup masks add
8 KiB per resident group. No per-nonce input buffer or pristine-key copy is made.
Job/prefix/input/layout changes invalidate preparation. For generic API inputs
whose nonce overlaps a full 32-byte block, the solver uses full hashing and
reports `usesCachedHash == false`; that path also allocates input copies and
8,896 workspace bytes per nonce. Zero-byte nonce fields can always use caching.

The requested batch size is an upper bound. A final short batch can use the
remaining nonce space. The miner then waits for changed input or a new prefix.
A target change alone leaves the cursor in place. The miner has no CPU
mining mode, performance profiles, autotuning, selectable kernels or prebuilt mining dataset.
The benchmark has JSON output; the mining command uses terminal status and the
separate JSONL telemetry stream. Hardware temperatures in degrees are not exposed;
telemetry reports the macOS thermal state and Low Power Mode.
