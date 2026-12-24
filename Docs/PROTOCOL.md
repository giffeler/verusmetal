# Protocol references

Protocol behavior was checked against primary sources from
[VerusCoin/node-stratum-pool](https://github.com/VerusCoin/node-stratum-pool)
(job fields and submission framing) and
[VerusCoin/verushash-node](https://github.com/VerusCoin/verushash-node)
(PBaaS hash-view normalization). These were inspected as protocol references;
their implementation files are not part of the miner. Local review copies are
under ignored `build/setup`.

## Version selection

The pool supplies the solution version in the first four bytes of the reserved
solution, in little-endian order. The miner uses the same selection for Metal
search and full CPU verification.

| Solution version | Hash | Handling |
| --- | --- | --- |
| 4–6 | VerusHash v2.2 | Legacy job layout |
| 7–8 | VerusHash v2.2 | PBaaS normalization |
| 9 | VerusHash v2.3 | PBaaS normalization with the updated round function |

All other versions fail closed. Version 9 needs a different hash even though
the header layout is unchanged. The decoder records the solution and hash
versions for each job. See the upstream [activation definitions](https://github.com/VerusCoin/VerusCoin/blob/5c7db9293eb0d141931707a785d77efddf066f63/src/primitives/solutiondata.h),
[header hashing](https://github.com/VerusCoin/VerusCoin/blob/5c7db9293eb0d141931707a785d77efddf066f63/src/primitives/block.cpp)
and [hash selection](https://github.com/VerusCoin/VerusCoin/blob/5c7db9293eb0d141931707a785d77efddf066f63/src/crypto/verus_clhash.h).
VerusMetal implements both versions in its own shared CPU/Metal core.

The PBaaS descriptor's two-byte field is the extra payload length, not the amount
of free space. Pool-reserved solution bytes can omit trailing zeros. The decoder
pads them to 1,344 bytes and requires headers plus declared extra data to end
at or before byte 1,329, preserving the final 15-byte nonce region.

## Supported mining flow

The decoder accepts the nine-field notify layout, block version `0x00010004`,
a 1,344-byte solution and solution versions 4–9. Unsupported layouts fail closed.
The pool target is a 32-byte big-endian integer; hash digests are compared as
little-endian integers. Pool-reserved solution bytes are preserved for submission;
only the canonical hash view clears the PBaaS non-canonical header fields.

The CPU prepares the input and key once for each mining job. Each GPU thread
searches one nonce and keeps its changes separate. The CPU recomputes each
candidate from the original job input and checks its target before submission.

The miner reserves the last 15 bytes for the subscription prefix and nonce. It
varies up to eight bytes after the prefix. For one to four available bytes it
starts at zero, issues a partial final batch when needed and waits for changed
work after exhaustion. Changing just the target or job ID preserves the cursor.

The client subscribes and authorizes, handles `mining.set_target`, `mining.notify`
and `mining.set_extranonce`, and submits the user, job ID, timestamp, header nonce
suffix and serialized solution. Jobs received before authorization are held until
ready. New jobs, targets and subscription prefixes invalidate previous work;
latest-job policy also discards earlier jobs when `clean_jobs` is false.

Connection loss invalidates work and triggers reconnects with 1–30 second
exponential backoff. Framing and pending submissions are bounded. TLS uses system
trust evaluation; plaintext requires an explicitly configured TCP endpoint.
