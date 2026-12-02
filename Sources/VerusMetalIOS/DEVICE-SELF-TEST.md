# On-device GPU self-test

Before entering pool credentials, tap **Run GPU self-test** in the app. It runs
one deterministic VerusHash input through both the CPU reference and the
Metal kernel, then compares the resulting 32-byte digest.

A passing result confirms that the app found its embedded Metal library, created
a Metal compute pipeline, dispatched a kernel and matched the CPU known-answer
result on that device. It does not validate a pool connection, mining throughput,
thermal endurance or accepted shares.
