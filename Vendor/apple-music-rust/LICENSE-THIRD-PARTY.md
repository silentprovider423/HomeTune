# Third-party and derived code

## hiro — parts of `crates/am-auth`

- Upstream: <https://github.com/WorldObservationLog/hiro>
- License: **AGPL-3.0-only**; the full text is in `crates/am-auth/LICENSE-hiro`.
- What was taken: the Apple device protocol code that this project ports to Rust,
  including ADI/Anisette state and Windows device parameters, the SAP setup handshake,
  Store/GrandSlam authentication, and the ADI provisioning tables, hardware-digest
  adjustment/mixer and provisioning sessions. The port keeps the reference constants
  and packet layouts.
- What was changed: Rust types and error handling, our own HTTP/plist layer, the
  `identity.json`/profile layout and the first-run provisioning flow. The provisioning
  vectors in `testdata/adi_provisioning_vector.json` were generated from the reference
  implementation and are used as a parity check.
- What this means: these modules remain under AGPL-3.0-only. The MIT OR Apache-2.0
  grant of the project applies to original code, not to the hiro-derived portions. A
  binary or source distribution that combines the hiro-derived modules with the rest
  of the project must comply with AGPL-3.0.

## kotone — `crates/am-fps`

- Upstream: <https://pypi.org/project/kotone/>
- License: MIT (full text in `crates/am-fps/LICENSE-kotone`)
- What was taken: the FairPlay Streaming SPC v2 / CKC / `cbcs` algorithms, ported to
  Rust and split into the modules listed in `crates/am-fps/src/lib.rs`.

## OpenH264 — animated covers outside Windows

- Upstream: <https://github.com/cisco/openh264>, compiled in through the `openh264` crate
- License: BSD-2-Clause, Copyright (c) 2013, Cisco Systems. All rights reserved. The
  text is in <https://github.com/cisco/openh264/blob/master/LICENSE>.

## References (no code copied)

| Project | License | Used for |
|---|---|---|
| AppleMusicDecrypt | AGPL-3.0 | architecture, manifest grammar, protocol details |
| Sidra | Blue Oak 1.0.0 | UX and desktop behaviour |
| Temari | MIT | early FairPlay analysis (now historical) |
| wrapper | AGPL-3.0 | early FairPlay context investigation (now historical) |

The licence text of AppleMusicDecrypt is kept in `docs/APPLEMUSICDECRYPT-LICENSE.txt`
for reference even though no source was copied.
