# On-device GPU self-test

Before entering pool credentials, tap **Run GPU self-test** in the app. It
compares deterministic CPU digests against Metal dispatches for the cached and
full-input kernels, including a strided nonce search.

A passing result confirms that the app found its embedded Metal library, created
both compute pipelines, dispatched the tested kernels and matched the CPU
reference digests on that device. It does not validate a pool connection, real
mining-job layout, sustained throughput, thermal endurance or accepted shares.
The CPU/GPU parity partition used during mining still requires separate pool-job
and nonce-boundary validation. A passing self-test is not a benchmark and does not
certify any other iPhone model or iOS release.
