# iOS build and device validation checklist

The CI workflow first compiles the C++ hash core and Metal kernels for
`arm64-apple-ios27.0`, then builds the native `VerusMetalIOS` application
without signing.

Before treating a release as usable, validate:

- [ ] iOS device build succeeds with Xcode 27.
- [ ] The embedded Metal library is found inside the app executable.
- [ ] CPU reference digest matches a one-nonce Metal search on the device.
- [ ] Partial nonce batches and nonce-space boundaries are handled safely.
- [ ] CPU even-nonce and GPU odd-nonce ranges are disjoint for every nonce width.
- [ ] CPU and GPU workers both stop promptly on a new job, stop request or
      thermal-pressure shutdown.
- [ ] CPU-found and GPU-found candidates are both accepted by the CPU reference
      verifier and correctly submitted to Stratum.
- [ ] Reconnect, target changes and share acknowledgements are exercised against
      a local or test Stratum endpoint.
- [ ] Repeated dispatches remain correct after memory pressure and thermal changes.
- [ ] The app stops GPU work when it enters the background.
- [ ] Overview, Mining and Settings tabs render correctly on the iPhone 12 mini.
- [ ] Pool, wallet and password fields support touch, keyboard navigation and
      keyboard dismissal without obscuring the start/stop controls.
- [ ] CPU worker choices are clamped to the device-reported processor count and
      GPU-only mode remains available.
- [ ] Worker-count and GPU-batch settings persist across relaunch and are locked
      while mining is active.
- [ ] CPU/GPU hashrate and share counters update without freezing scrolling or
      blocking touch input.
- [ ] A real pool reports accepted shares; submitted shares alone are not proof.

The GitHub-hosted Apple Silicon runner is a build host, not an iPhone 12 mini.
A simulator smoke test is useful but cannot replace validation on the A14 device.
