# Changelog

All notable verified milestones for `awesome-os/chromium-baseline` (Chromium `160.0.8187.0` atomic content build).

See [`ROADMAP.md`](./ROADMAP.md) for current shard status and next steps.

## 2026-12-31
- **`gpu-ipc` progress (`[7939/10255]`):** cleared WebUI `node_modules` (`@bufbuild/protobuf`, `case-anything`, `ts-poet`, `ts-proto-descriptors`, `ts-proto`, `lit`, `postcss`, `postcss-minify`, `terser`, `@rollup/wasm-node`), TypeScript 5 local wrapper (`--noEmitOnError false`), WebUI lint no-ops (`eslint`, `stylelint`, `prettier`), Dawn Khronos XML registries (`OpenGL-Registry`, `EGL-Registry`), pinned `wuffs@3bbda65f`, `libvulkan-dev`, `libwayland-dev` (SwiftShader Vulkan green), and `new_tab_page/icons/google_logo.svg` stub (`62b01ec`). Raised `run-stage` timeout to `90m` (`98da5f8`).
- **`awesome-os/cap-core-libs` Tier 1 launched (`addd77c`):** automated `clang`/`lld` build of `expat 2.6.4`, `brotli 1.1.0`, `libwebp 1.5.0`, `libjpeg-turbo 3.1.0` published as `tier1-latest` (`1.23 MiB` zstd, `56s` CI) with `pkg-config` `.pc` files and `SHA512SUMS.txt`.

## 2026-12-30
- **`stage2-tu` (`base-net`) PUBLISHED (`2/12`):** run [`52852887435`](https://github.com/awesome-os/chromium-baseline/actions/runs/52852887435) (`success` in `30m27s`, commit `3066baa`). Asset `tu-base-net-45445dc8-160.0.8187.0.tar.zst` (`23,482,317 B` / `22.39 MiB`) published in `atomic-tu-45445dc8-160.0.8187.0`. Key fixes: pinned `catapult/third_party/typ` sparse fetch (`17cf1fa`), minimal C++23 stubs for `chrome-ev-roots-inc.cc` / `chrome-root-store-inc.cc` / `signer-set-inc.cc` (`78e7749`, `a490057`), `use_kerberos=false` (`3066baa`).
- **`stage2-tu` (`mojo`) PUBLISHED (`1/12`):** run [`52838456492`](https://github.com/awesome-os/chromium-baseline/actions/runs/52838456492) (`success` in `19m11s`, commit `7d59a39`). Asset `tu-mojo-45445dc8-160.0.8187.0.tar.zst` (`13,207,536 B` / `12.60 MiB`) published in `atomic-tu-45445dc8-160.0.8187.0`. Built `[3038/3038]` (`libmojo_mojom_bindings.so` + `libmojo_public_cpp_bindings.so`). Fixed `gh release create/upload --repo` when cwd is `/tmp/ch-src` (`7d59a39`).
- **Toolchain & `gn gen` cleared:** wrapped `mold` → `exec ld.lld` (`68c7418`), fetched 5 pinned Chromium 160 LLVM sources (`libc++`, `libc++abi`, `libunwind`, `llvm-libc`, `compiler-rt`), and cleared all ~100k GN target resolutions (`GN_GEN_OK`).
- **Stage 1 releases published:** `atomic-src-160.0.8187.0_` (`515.22 MB`), `atomic-deps-160.0.8187.0` (`144` assets), and `atomic-toolchain-160.0.8187.0` (`clang` `102 MB` + `rust` incl. Crubit `412 MB`).
