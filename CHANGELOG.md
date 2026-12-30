# Changelog

Bondify follows [Semantic Versioning](https://semver.org/). Until 1.0, minor versions may change the
wire protocol or settings format; each entry says so when it does. Platform support is described only
as far as an automated gate or a named real-device test has shown it (see `RELEASE_READINESS.md`).

## 0.1.0-alpha — unreleased

The first tagged prerelease. Not production-ready, not independently audited, and not yet validated on
real Android or Windows hardware. Do not use it as your only VPN.

### Bonding core and relay (BOND/1)
- Noise-based one-path tunnel, multipath with PATH_ADD/PATH_DROP and probing, GSN reordering.
- Weighted-goodput, min-RTT/cwnd and head-of-line-aware schedulers.
- REDUNDANT mode, adaptive Reed-Solomon FEC, authenticated ACK/SACK, bounded retransmission and
  path-death recovery.
- Relay: rate-limited handshakes, per-client serialised first handshakes with explicit IP-lease
  ownership (fresh leases are released on every failure path), PATH_ADD identity binding, zero-path reap
  grace, and recent-activity preservation during session reaping.
- Traffic classification, BULK pacing and headroom, per-path budgets and desktop split-tunnel bypass routes.
- PairBond share mode: explicit single-use pairing codes, opaque ciphertext peer forwarding and immediate revoke.

### Android
- VpnService client over a gomobile AAR, runtime path churn and multi-interface handover.
- Client identity in Android Keystore, validated before tunnel use, with migration from the legacy store.
- Portable multi-interface settings applied to the VPN runtime; stable path labels validated before FD adoption.
- Unsigned release APK built on every pull request.

### Windows
- Wintun client with tray support, dual-stack relay egress binding and fail-closed multipath uplink selection.
- Installer that fails closed on malformed privileged inputs; route CIDRs validated before deletion.
- Release archive admission: safe paths, bounded payload sizes, PE architecture binding.

### Accounts, settings and diagnostics
- Device enrollment: server-generated one-time claim credentials, durable commits, device inventory,
  revoke and account-scoped claim cancellation, strict cross-platform wire contract.
- Settings: bounded multi-interface preferences, canonical fail-closed profile admission, atomic persistence,
  symlinked-parent rejection.
- Diagnostics: loopback-only redacted endpoint with DNS-rebinding Host checks, crash-durable support exports,
  `scripts/collect-support-bundle.sh`.

### Release engineering
- Release workflow for Windows/Linux/relay packages and the Android APK with SHA-256 checksums,
  artifact-completeness and tag-ancestry gates.
- Networking regression, PairBond, PMTU/WAN churn chaos, soak, relay overload, protocol fuzz,
  CodeQL and govulncheck gates.

### Known gaps before a stable release
- Real-device validation: Android Wi-Fi + cellular bonding and 30-minute screen-off, Windows clean install,
  PairBond phone-to-host, heterogeneous dual-WAN (`RELEASE_READINESS.md`).
- Signed Windows and Android artifacts; external protocol/crypto review; key-rotation story.
