# xxHash integration (XXH3-128 content fingerprints)

DigUp's global content de-duplication needs a fast, stable, non-cryptographic 128-bit fingerprint. It uses
**XXH3-128** from [Cyan4973/xxHash](https://github.com/Cyan4973/xxHash), BSD 2-Clause.

## What is fetched, and how it is verified

`scripts/fetch-vendor.sh` downloads two files from the pinned tag **v0.8.3** (commit `e626a72`):

- `xxhash.h` — the single-header amalgamation (268,319 bytes), git blob `78fc2e8dbf6db809650fbb59762c5566a71677ca`.
- `xxhash.c` — the one-translation-unit driver (1,855 bytes), git blob `e60cc37f13c27ff0668ec2535937df3f4c097ec2`.

They are laid out in `Vendor/xxhash/` (out of git, like `Vendor/miniz` and `Vendor/stb`), and `Package.swift` declares a
`.target(name: "CxxHash", path: "Vendor/xxhash")` — the same pattern as `CMiniz`/`CStb`, so SwiftPM compiles `xxhash.c`
(with `XXH_STATIC_LINKING_ONLY` + `XXH_IMPLEMENTATION`) and auto-generates the module DigUpKit imports as `CxxHash`.

## Why git blob SHA, not a content SHA-256

The existing vendors (`sqlite.zip`, `miniz.zip`, `stb_*.h`, …) are pinned by SHA-256 of their downloaded bytes in
`scripts/vendor-checksums.json`. Do the two contents differ? A content SHA-256 and a git blob SHA are both exact-byte
digests, but a git blob SHA (`SHA-1("blob <size>\0" + content)`) is something the xxHash repository itself publishes for
every file at every tag, so it can be looked up and cited without ever locally downloading the bytes. That is what pins
the version here: the two blob SHAs above are the exact bytes of xxHash v0.8.3, whatever transport delivered them, and
`fetch-vendor.sh` fails closed on any mismatch.

(If you prefer a content SHA-256, download the two files once on a machine with the toolchain and add their SHA-256 to
`vendor-checksums.json`, then switch the two inline `blob SHA-1 mismatch` checks to the existing `download`-style
content-hash path. The git blob SHA is equally strong for this purpose and needs no such extra step.)

## Using it from Swift

`ContentHasher.of(_:blockBytes:shouldStop:)` (in `Sources/DigUpKit/ContentHash.swift`) streams the file 4 MB at a time
through `XXH3_createState` / `XXH3_128bits_reset` / `XXH3_128bits_update` / `XXH3_128bits_digest`, so a >1 GB file's
bytes never sit in memory at once and a long hash can be cancelled (its `shouldStop` closure). The result is a
`ContentHash` of the 16 canonical bytes (low64 then high64, little-endian), which `IndexStore` stores in `content.content_hash`.

## macOS note (build wiring)

`CxxHash` is declared in `Package.swift` for every platform, and `DigUpKit` imports it unconditionally, so **macOS builds
now also need `Vendor/xxhash/` present**. The macOS `build.sh` and the `macos` CI job currently run `scripts/build-llama.sh`
but not `scripts/fetch-vendor.sh`. Until that is wired (one line: run `scripts/fetch-vendor.sh` before `swift build` on
macOS), macOS builds from a fresh clone will fail to find the header. The Windows/Linux flows already run
`scripts/fetch-vendor.sh` and are unaffected.
