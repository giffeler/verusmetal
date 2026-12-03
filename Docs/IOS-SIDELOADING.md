# iOS sideloading and re-signing

VerusMetal's iOS workflow produces an **unsigned, arm64 device IPA** intended to be signed by the installation tool used by the device owner.

## Supported workflow

The same unsigned IPA is the input for re-signing tools such as ESign, KSign, AltStore / AltServer, Sideloadly, and other tools that accept a standard unsigned iOS IPA.

The project does not embed a developer certificate, provisioning profile, or app-specific entitlement in the unsigned artifact. The signing tool supplies the signature and provisioning profile appropriate to the user's Apple ID, certificate, device registration, and installation method.

## Important limits

"Re-signing compatible" means the archive has a conventional Payload/VerusMetal.app layout, an iOS arm64 executable, a valid Info.plist, and no stale signature or embedded provisioning profile. It does **not** mean every certificate or signing service can install it on every device.

Installation can still fail because of certificate revocation/expiry, provisioning-profile device limits or UDID registration, bundle-ID conflicts, entitlement restrictions, Apple account limits, iOS policy, or an incompatible signing workflow. AltStore normally uses AltServer and the user's Apple ID; it is not equivalent to importing an arbitrary IPA into every third-party signer.

The app targets iOS 17.0 or later. The current build target is iPhone-only and arm64. A successful CI build and archive validation do not prove that a particular re-signed copy launches on a physical iPhone. A real-device install, launch, CPU/Metal self-test, and pool-share acceptance test remain required.

## CI validation

After packaging, CI runs:

    bash scripts/validate-ios-resign-ipa.sh build/VerusMetal-unsigned.ipa

The validator checks ZIP integrity, the standard Payload layout, bundle identifier, executable, minimum iOS version, arm64 architecture for bundled Mach-O files, and absence of embedded provisioning profiles or stale code signatures.

The artifact is deliberately unsigned. Do not add a certificate, provisioning profile, or entitlements file to the shared IPA. Signing tools should perform those steps for each user's own installation method.
