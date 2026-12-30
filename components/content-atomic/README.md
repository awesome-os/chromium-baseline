# `components/content-atomic/` — Trimmed Atomic Content Layer Recipe

Builds the volatile C++ interior (`content` + `blink` + `cc` + `viz` + `mojo`) as **one atomic, version-locked `SemVer-Triplet` bundle** behind the narrow `sectium_*` C ABI — while keeping the **C-ABI leaves** (`libv8`, `libuv`, `openssl`, `zstd`, `zlib-ng`, `harfbuzz`, `ada`, `mimalloc`, `vulkan`, `skia`, `dawn`) deduplicated via Holo v11 CAS.

## Files

- [`atomic-content.gn`](atomic-content.gn) — release-only, zero-symbol, feature-stripped GN profile (`use_lld = true`, `cc_wrapper = "sccache"`, dead Chrome features disabled).
- [`sparse-checkout.txt`](sparse-checkout.txt) — `--no-history` sparse-checkout exclusion list dropping `web_tests`, `catapult`, Android/iOS SDKs, test data, and Chrome UI assets.
- [`.github/workflows/release-atomic-content.yml`](../../.github/workflows/release-atomic-content.yml) — manual `workflow_dispatch` planner/builder (`dry_run: true` by default so daily CI stays fast).

## Local / Burst-Builder Usage

```sh
# 1. Inspect plan without pulling Chromium source
cat components/content-atomic/atomic-content.gn
cat components/content-atomic/sparse-checkout.txt

# 2. On a builder with persistent sccache (R2/S3/LAN/local NVMe):
gn gen out/atomic --args="$(cat components/content-atomic/atomic-content.gn)"
autoninja -C out/atomic content_shell
```

## Sub-100 GB Runner Strategy

1. **Never build cold on ephemeral 14 GB GitHub-hosted runners** — split into:
   - **Stage A (Source cache):** single `--depth=1 --no-history` sparse checkout mirrored once per Chromium milestone (weekly/bi-weekly) into an object-storage tarball (`R2`/`S3`/LAN NVMe).
   - **Stage B (Remote `sccache` / CAS TU cache):** key every compiled `.o` by `(compiler, args.gn SHA-256, preprocessed source hash)` in R2/S3/LAN CAS so point-release security bumps only recompile touched `.cc` files.
   - **Stage C (Sharded TU fan-out):** distribute independent compilation batches across cheap small runners (or local workstation / RTX box) that fetch only the needed source shard + write `.o` files back to shared `sccache`.
   - **Stage D (Thin link & sign):** one final `lld` link step produces `libsectium_content.{so,dll,dylib}` + `manifest.json` + `SHA512SUMS.txt` tagged with one `SemVer-Triplet`.
2. **Release cadence:** only rebuild when `upstream/UPSTREAM-LOCK.json` advances a milestone or security patch — never on ordinary Awesome-OS commits.
