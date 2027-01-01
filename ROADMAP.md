# Chromium Atomic Content Layer Roadmap (`160.0.8187.0`)

Goal: build and publish **`libsectium_content.so`** as resumable, SHA-512-verified shards on **free GitHub Actions + GitHub Releases** (zero R2/S3/LAN, zero 100 GB local checkout).

Tracked live in [`awesome-os/infra#26`](https://github.com/awesome-os/infra/issues/26). See [`CHANGELOG.md`](./CHANGELOG.md) for verified milestones.

> **Honesty flag:** `isNativeBrowser: false` until `stage3-link` (`libsectium_content.so`) links and passes smoke tests.

---

## Stage Overview

| Stage | Status | Artifact / Details |
| :--- | :--- | :--- |
| `stage1a` Source Snapshot | ✅ Done | Release `atomic-src-160.0.8187.0_` (`src/` `515.22 MB` + `SHA512SUMS.txt` + `atomic-deps-manifest.json`) |
| `stage1c` DEPS Mirror | ✅ Done | Release `atomic-deps-160.0.8187.0` (`144` assets; pinned `wuffs` fetched directly in `stage-runner.sh`) |
| `stage1d` Pinned Toolchain | ✅ Done | Release `atomic-toolchain-160.0.8187.0` (`clang` `102 MB` + `rust` incl. Crubit `412 MB`) + 5 pinned LLVM sources |
| `gn gen` | ✅ Done | `GN_GEN_OK` (~100k target resolutions cleared) |
| `stage2-tu` (12 shards) | 🟡 In Progress (`7/12`) | Published in `atomic-tu-45445dc8-160.0.8187.0` |
| `stage3-link` | ⏳ Pending | Link `libsectium_content.so` from published TU shards |

---

## `stage2-tu` Shard Checklist (`components/content-atomic/stage-shards.json`)

| # | Shard | GN Target | Depends On | Status |
| :--- | :--- | :--- | :--- | :--- |
| 1 | `mojo` | `//mojo/public/cpp/bindings` | — | ✅ Published (`12.60 MiB` zstd, `[3038/3038]`) |
| 2 | `base-net` | `//net` | `mojo` | ✅ Published (`22.39 MiB` zstd, `[4182/4182]`) |
| 3 | `gpu-ipc` | `//gpu/ipc/service` | `mojo` | ✅ Published (`52.92 MiB` zstd, `[10255/10255]`) |
| 4 | `viz` | `//components/viz/service` | `gpu-ipc` | ✅ Published (`90.82 MiB` zstd, `[18753/18753]`) |
| 5 | `cc` | `//cc` | `viz` | ✅ Published (`75.69 MiB` zstd, `[15747/15747]`) |
| 6 | `blink-platform` | `//third_party/blink/renderer/platform` | `mojo`, `cc` | ✅ Published (`121.46 MiB` zstd, `[20978/20978]`) |
| 7 | `blink-core-01` | `//third_party/blink/renderer/core:all_generators` | `blink-platform` | ✅ Green (`8m23s`, codegen-only `gen/`) |
| 8 | `blink-core-02` | `//third_party/blink/renderer/core:core_hot` | `blink-platform` | 🟡 Running (`53199823353`) |
| 9 | `blink-core-03` | `//third_party/blink/renderer/core` | `blink-core-01`, `blink-core-02` | ⏳ Pending |
| 10 | `blink-modules` | `//third_party/blink/renderer/modules` | `blink-core-03` | ⏳ Pending |
| 11 | `content-01` | `//content/common` | `base-net`, `blink-modules` | ⏳ Pending |
| 12 | `content-02` | `//content/browser` | `content-01` | ⏳ Pending |

---

## Independent Shared Leaf Libraries ([`awesome-os/cap-core-libs`](https://github.com/awesome-os/cap-core-libs))

Instead of relying solely on apt system libs for `use_system_* = true`, core C/C++ leaf libraries are built independently with `clang`/`lld`, stripped, `pkg-config`-verified, and published with `SHA512SUMS.txt` so Chromium, `node-b8g`, Skia/Dawn, and UGDF share one up-to-date prefix via `PKG_CONFIG_PATH`:

- **Tier 1 (✅ Published `tier1-latest`, `1.23 MiB`):** `expat 2.6.4`, `brotli 1.1.0`, `libwebp 1.5.0`, `libjpeg-turbo 3.1.0`
- **Tier 2 (✅ Published `core-libs-latest`):** `libpng 1.6.45`, `freetype 2.13.3`, `harfbuzz 12.3.2`
- **Tier 3 (✅ Published `core-libs-latest`, `2.91 MiB` total):** `zlib-ng 2.2.4` (`-DZLIB_COMPAT=ON`)
- **Wired into `stage-runner.sh`:** downloads `core-libs-latest`, verifies `SHA512SUMS.txt`, and prepends `PKG_CONFIG_PATH=/tmp/aos-core/lib/pkgconfig` (with automatic fallback to apt system libs; opt out with `USE_AOS_CORE_LIBS=0`).


---

## B8G Enterprise Replacements

Upstream Chromium subsystems that the atomic content build drops or stubs are tracked in [`components/content-atomic/b8g-replacements.json`](./components/content-atomic/b8g-replacements.json). Each maps to a B8G-owned component. `stage1e-graph-plan` tags missing-input groups with the replacement that owns them (`[-> b8g_...]`).

| Dropped upstream | B8G component | Status |
| :--- | :--- | :--- |
| `third_party/google_benchmark` | [`b8g_benchmarks`](https://github.com/awesome-os/b8g-benchmarks) | active |
| `third_party/dawn/third_party/webgpu-cts` | `b8g_webgpu_cts` | planned |
| `third_party/test_fonts` | `b8g_test_fonts` | planned |
| `third_party/devtools-frontend` | `b8g_devtools` | planned |
| `third_party/catapult` | `b8g_telemetry` | planned |
| `third_party/updater` | `b8g_updater` | planned |
| `net/data/ssl/chrome_root_store` | `b8g_root_store` | planned |
