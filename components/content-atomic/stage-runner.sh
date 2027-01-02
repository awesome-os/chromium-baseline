#!/usr/bin/env bash
set -euo pipefail

STAGE="${1:-plan}"
MILESTONE_INPUT="${2:-}"
DRY_RUN="${3:-true}"
SHARD="${4:-}"
TARGET_OS="${5:-linux-x64}"

MILESTONE="${MILESTONE_INPUT:-$(node -e "const l=require('./alignment/chromium-baseline-lock.json'); console.log(l.chromiumBaseline.milestone);")}"
SAFE_M="$(printf '%s' "$MILESTONE" | tr -c 'a-zA-Z0-9._-' '_')"
SRC_TAG="atomic-src-${SAFE_M}"
if ! gh release view "$SRC_TAG" >/dev/null 2>&1 && gh release view "${SRC_TAG}_" >/dev/null 2>&1; then
  SRC_TAG="${SRC_TAG}_"
fi
DEPS_TAG="atomic-deps-${SAFE_M}"
TOOLCHAIN_TAG="atomic-toolchain-${SAFE_M}"

case "$STAGE" in
  plan)
    node --input-type=module -e '
      import fs from "node:fs";
      import crypto from "node:crypto";
      import { planResumableShards } from "./components/content-atomic/stage-manifest.mts";
      const gn = fs.readFileSync("components/content-atomic/atomic-content.gn", "utf8");
      const cfg = JSON.parse(fs.readFileSync("components/content-atomic/stage-shards.json", "utf8"));
      const gnSha256 = crypto.createHash("sha256").update(gn).digest("hex");
      const plan = planResumableShards(cfg, {
        milestone: process.argv[1],
        gnSha256,
        onlyShard: process.argv[2] && process.argv[2] !== "all" ? process.argv[2] : null,
      });
      console.log(JSON.stringify({
        schema: "awesome-os/atomic-content-build-plan/v2",
        storage: "github-releases",
        targetOs: process.argv[3],
        stage: "plan",
        dryRun: process.argv[4] === "true",
        milestone: process.argv[1],
        gnSha256,
        isNativeBrowserBuilt: false,
        ...plan,
      }, null, 2));
    ' "$MILESTONE" "$SHARD" "$TARGET_OS" "$DRY_RUN"
    ;;

  stage1-src)
    if gh release view "$SRC_TAG" >/dev/null 2>&1 && gh release view "$SRC_TAG" --json assets --jq '.assets[].name' | grep -qx 'SHA512SUMS.txt'; then
      echo "Already cached in GitHub Release ${SRC_TAG} — skipping fetch."
      exit 0
    fi
    sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL || true
    mkdir -p /tmp/chromium-src /tmp/out
    git -C /tmp/chromium-src init
    git -C /tmp/chromium-src remote add origin https://github.com/chromium/chromium.git
    git -C /tmp/chromium-src config core.sparseCheckout true
    git -C /tmp/chromium-src sparse-checkout set --no-cone --stdin < components/content-atomic/sparse-checkout.txt
    git -C /tmp/chromium-src fetch --depth=1 --filter=blob:none origin "refs/tags/${MILESTONE}:refs/tags/${MILESTONE}"
    git -C /tmp/chromium-src checkout --detach "refs/tags/${MILESTONE}"
    tar -C /tmp/chromium-src --exclude=.git -cf - . | zstd -T0 -3 | split -b 1800M - "/tmp/out/${SRC_TAG}.tar.zst.part-"
    (cd /tmp/out && sha512sum "${SRC_TAG}.tar.zst.part-"* > SHA512SUMS.txt)
    rm -rf /tmp/chromium-src
    gh release create "$SRC_TAG" --title "Atomic Content Source Snapshot (${SRC_TAG})" \
      --notes "Sparse --depth=1 --filter=blob:none Chromium source snapshot chunked at <= 1.8 GiB." || true
    gh release upload "$SRC_TAG" /tmp/out/* --clobber
    ;;

  stage1b-deps)
    mkdir -p /tmp/src-in /tmp/deps-out
    gh release download "$SRC_TAG" --pattern '*.tar.zst.part-*' --dir /tmp/src-in
    gh release download "$SRC_TAG" --pattern 'SHA512SUMS.txt' --dir /tmp/src-in
    (cd /tmp/src-in && sha512sum -c SHA512SUMS.txt)
    cat /tmp/src-in/"${SRC_TAG}".tar.zst.part-* | zstd -dc | tar -xOf - ./DEPS > /tmp/deps-out/DEPS
    rm -rf /tmp/src-in
    node --input-type=module -e '
      import fs from "node:fs";
      import { parseChromiumDeps } from "./components/content-atomic/deps-parser.mts";
      const raw = fs.readFileSync("/tmp/deps-out/DEPS", "utf8");
      const manifest = parseChromiumDeps(raw, process.argv[1]);
      fs.writeFileSync("/tmp/deps-out/atomic-deps-manifest.json", JSON.stringify(manifest, null, 2) + "\n");
      console.log(JSON.stringify({ totalParsed: manifest.totalParsed, keptCount: manifest.keptCount, skippedCount: manifest.skippedCount }, null, 2));
    ' "$MILESTONE"
    (cd /tmp/deps-out && sha512sum atomic-deps-manifest.json > DEPS-MANIFEST.sha512)
    gh release upload "$SRC_TAG" /tmp/deps-out/atomic-deps-manifest.json /tmp/deps-out/DEPS-MANIFEST.sha512 --clobber
    ;;

  stage1c-mirror-deps)
    mkdir -p /tmp/deps-meta /tmp/deps-cache
    gh release download "$SRC_TAG" --pattern 'atomic-deps-manifest.json' --dir /tmp/deps-meta
    if ! gh release view "$DEPS_TAG" >/dev/null 2>&1; then
      gh release create "$DEPS_TAG" --title "Atomic Content DEPS Cache (${DEPS_TAG})" \
        --notes "Content-addressed Chromium DEPS shards (<= 250 MiB target) for Phase 2 resumable Ninja builds."
    fi
    EXISTING="$(gh release view "$DEPS_TAG" --json assets --jq '.assets[].name' 2>/dev/null || true)"
    export EXISTING
    gh release download "$DEPS_TAG" --pattern 'SHA512SUMS.txt' --dir /tmp/deps-cache 2>/dev/null || true
    node --input-type=module -e '
      import fs from "node:fs";
      const m = JSON.parse(fs.readFileSync("/tmp/deps-meta/atomic-deps-manifest.json", "utf8"));
      const existing = new Set((process.env.EXISTING || "").split(/\r?\n/).filter(Boolean));
      const only = process.argv[1] || "";
      const limit = Number(process.env.MAX_DEPS_PER_RUN || "45");
      const rows = m.deps.filter(d =>
        !d.repoUrl.includes("chrome-internal.googlesource.com") &&
        (only === "all" ? true : (only ? (d.path.includes(only) || d.category === only) : d.category !== "other")) &&
        !existing.has(d.assetName)
      ).slice(0, limit);
      for (const r of rows) console.log([r.path, r.repoUrl, r.sha, r.assetName].join("\t"));
    ' "$SHARD" > /tmp/deps-meta/queue.tsv
    export GIT_LFS_SKIP_SMUDGE=1
    echo "Queued $(wc -l < /tmp/deps-meta/queue.tsv) public core deps for mirroring into ${DEPS_TAG}."
    while IFS=$'\t' read -r DPATH DURL DSHA DASSET; do
      [ -n "${DPATH:-}" ] || continue
      echo "Mirroring ${DPATH}@${DSHA:0:8} -> ${DASSET}"
      WORK="/tmp/dep-work"
      rm -rf "$WORK" && mkdir -p "$WORK"
      if git -C "$WORK" init -q && git -C "$WORK" remote add origin "$DURL" && git -C "$WORK" fetch --depth=1 origin "$DSHA" >/dev/null 2>&1 && git -C "$WORK" checkout -q --detach FETCH_HEAD; then
        tar -C "$WORK" --exclude=.git -cf - . | zstd -T0 -3 -o "/tmp/deps-cache/${DASSET}"
        SIZE_B="$(stat -c%s "/tmp/deps-cache/${DASSET}")"
        if [ "$SIZE_B" -le 1887436800 ]; then
          (cd /tmp/deps-cache && sha512sum "$DASSET" >> SHA512SUMS.txt)
          gh release upload "$DEPS_TAG" "/tmp/deps-cache/${DASSET}" --clobber
          echo "OK ${DASSET} (${SIZE_B} B)"
        else
          echo "SKIP_TOO_LARGE ${DASSET} (${SIZE_B} B)"
        fi
        rm -f "/tmp/deps-cache/${DASSET}"
      else
        echo "FETCH_FAILED ${DPATH}@${DSHA:0:8}"
      fi
      rm -rf "$WORK"
    done < /tmp/deps-meta/queue.tsv
    if [ -s /tmp/deps-cache/SHA512SUMS.txt ]; then
      gh release upload "$DEPS_TAG" /tmp/deps-cache/SHA512SUMS.txt --clobber
    fi
    ;;

  stage1d-toolchain)
    if gh release view "$TOOLCHAIN_TAG" >/dev/null 2>&1 && gh release view "$TOOLCHAIN_TAG" --json assets --jq '.assets[].name' | grep -qx 'SHA512SUMS.txt'; then
      echo "Already cached in GitHub Release ${TOOLCHAIN_TAG} — skipping fetch."
      exit 0
    fi
    sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL || true
    mkdir -p /tmp/tc-src /tmp/tc-in /tmp/tc-out
    gh release download "$SRC_TAG" --pattern '*.tar.zst.part-*' --dir /tmp/tc-in
    gh release download "$SRC_TAG" --pattern 'SHA512SUMS.txt' --dir /tmp/tc-in
    (cd /tmp/tc-in && sha512sum -c SHA512SUMS.txt)
    # Extract only tools/clang/scripts, tools/rust, and build/config needed by update scripts
    cat /tmp/tc-in/"${SRC_TAG}".tar.zst.part-* | zstd -dc | tar -C /tmp/tc-src -xf - ./tools/clang/scripts ./tools/rust ./DEPS ./build/config 2>/dev/null || true
    rm -rf /tmp/tc-in
    cd /tmp/tc-src
    python3 tools/clang/scripts/update.py --output-dir=/tmp/tc-src/third_party/llvm-build/Release+Asserts
    python3 tools/rust/update_rust.py
    du -sh third_party/llvm-build third_party/rust-toolchain || true
    tar -C /tmp/tc-src -cf - third_party/llvm-build/Release+Asserts | zstd -T0 -3 | split -b 1800M - "/tmp/tc-out/clang-toolchain-${SAFE_M}.tar.zst.part-"
    tar -C /tmp/tc-src -cf - third_party/rust-toolchain | zstd -T0 -3 | split -b 1800M - "/tmp/tc-out/rust-toolchain-${SAFE_M}.tar.zst.part-"
    (cd /tmp/tc-out && sha512sum *.tar.zst.part-* > SHA512SUMS.txt)
    ls -lh /tmp/tc-out/
    cd "${GITHUB_WORKSPACE:-$OLDPWD}"
    rm -rf /tmp/tc-src
    gh release create "$TOOLCHAIN_TAG" --title "Atomic Content Pinned Toolchain (${TOOLCHAIN_TAG})" \
      --notes "Chromium ${MILESTONE} pinned prebuilt clang/llvm and rust-toolchain (includes Crubit) chunked at <= 1.8 GiB." || true
    gh release upload "$TOOLCHAIN_TAG" /tmp/tc-out/* --clobber
    ;;

  stage2-tu|stage1e-graph-plan)
    WORK_DIR="$PWD"
    if [ "$STAGE" = "stage1e-graph-plan" ]; then
      SHARD_ID="${SHARD:-content-browser}"
      PLAN_MODE=plan
    else
      SHARD_ID="${SHARD:-mojo}"
      PLAN_MODE=tu
    fi
    GN_SHA8="$(sha256sum components/content-atomic/atomic-content.gn | cut -c1-8)"
    TU_TAG="atomic-tu-${GN_SHA8}-${SAFE_M}"
    TU_ASSET="tu-${SHARD_ID}-${GN_SHA8}-${SAFE_M}.tar.zst"
    NINJA_TARGET="$(node --input-type=module -e '
      import fs from "node:fs";
      const cfg = JSON.parse(fs.readFileSync("components/content-atomic/stage-shards.json", "utf8"));
      const s = cfg.shards.find(x => x.id === process.argv[1]);
      if (!s) {
        if (process.argv[2] === "plan") { console.log("//content/browser"); process.exit(0); }
        console.error("Unknown shard:", process.argv[1]); process.exit(1);
      }
      console.log(s.ninjaTarget);
    ' "$SHARD_ID" "$PLAN_MODE")"

    if [ "$STAGE" = "stage2-tu" ] && gh release view "$TU_TAG" >/dev/null 2>&1 && gh release view "$TU_TAG" --json assets --jq '.assets[].name' | grep -qx "$TU_ASSET"; then
      echo "Already cached in ${TU_TAG}/${TU_ASSET} — skipping compile."
      exit 0
    fi

    sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL || true
    sudo apt-get update -qq && sudo apt-get install -y -qq \
      ninja-build clang lld unzip curl python3 zstd pkg-config \
      libpango1.0-dev libglib2.0-dev libnss3-dev libdbus-1-dev libatk1.0-dev \
      libatk-bridge2.0-dev libcups2-dev libdrm-dev libxkbcommon-dev \
      libxcomposite-dev libxdamage-dev libxfixes-dev libxrandr-dev libgbm-dev \
      libasound2-dev libpci-dev libexpat1-dev libfreetype6-dev libharfbuzz-dev \
      libfontconfig1-dev libpng-dev libjpeg-dev libwebp-dev libbrotli-dev \
      zlib1g-dev libatspi2.0-dev libx11-xcb-dev libxcb1-dev libxcb-dri3-dev libxshmfence-dev libvulkan-dev libwayland-dev libgl-dev libglx-dev libegl-dev libgles-dev spirv-tools spirv-headers gperf nasm libpulse-dev libudev-dev >/dev/null
    if [ ! -f /usr/include/spirv-tools/libspirv.hpp ]; then
      rm -rf /tmp/spirv-hdr && git clone --depth 1 -q https://github.com/KhronosGroup/SPIRV-Tools.git /tmp/spirv-hdr
      sudo mkdir -p /usr/include/spirv-tools
      sudo cp -a /tmp/spirv-hdr/include/spirv-tools/. /usr/include/spirv-tools/
      rm -rf /tmp/spirv-hdr
      echo "INSTALLED_SPIRV_TOOLS_HEADERS=ok"
    fi
    if [ ! -f /usr/include/vulkan/utility/vk_struct_helper.hpp ]; then
      rm -rf /tmp/vk-hdr && git clone --depth 1 -q https://github.com/KhronosGroup/Vulkan-Headers.git /tmp/vk-hdr
      sudo mkdir -p /usr/include/vulkan /usr/include/vk_video
      sudo cp -a /tmp/vk-hdr/include/vulkan/. /usr/include/vulkan/
      sudo cp -a /tmp/vk-hdr/include/vk_video/. /usr/include/vk_video/
      rm -rf /tmp/vk-hdr
      rm -rf /tmp/vk-util && git clone --depth 1 -q https://github.com/KhronosGroup/Vulkan-Utility-Libraries.git /tmp/vk-util
      sudo mkdir -p /usr/include/vulkan/utility
      sudo cp -a /tmp/vk-util/include/vulkan/utility/. /usr/include/vulkan/utility/
      rm -rf /tmp/vk-util
      echo "INSTALLED_VK_HEADERS_AND_UTILITY=ok"
    fi
    mkdir -p /tmp/tools /tmp/ch-src /tmp/src-in /tmp/deps-in /tmp/tu-out
    curl -fsSL "https://chrome-infra-packages.appspot.com/dl/gn/gn/linux-amd64/+/latest" -o /tmp/tools/gn.zip
    unzip -qo /tmp/tools/gn.zip -d /tmp/tools
    export PATH="/tmp/tools:$PATH"
    gn --version && ninja --version && clang --version | head -n 1

    # 1. Unpack verified Stage 1 src/
    gh release download "$SRC_TAG" --pattern '*.tar.zst.part-*' --dir /tmp/src-in
    gh release download "$SRC_TAG" --pattern 'SHA512SUMS.txt' --dir /tmp/src-in
    gh release download "$SRC_TAG" --pattern 'atomic-deps-manifest.json' --dir /tmp/deps-in
    (cd /tmp/src-in && sha512sum -c SHA512SUMS.txt)
    cat /tmp/src-in/"${SRC_TAG}".tar.zst.part-* | zstd -dc | tar -C /tmp/ch-src -xf -
    rm -rf /tmp/src-in

    # 2. Unpack mirrored Stage 1c core deps into exact relative paths
    gh release download "$DEPS_TAG" --pattern '*.tar.zst' --dir /tmp/deps-in
    node --input-type=module -e '
      import fs from "node:fs";
      const m = JSON.parse(fs.readFileSync("/tmp/deps-in/atomic-deps-manifest.json", "utf8"));
      for (const d of m.deps) {
        const archive = `/tmp/deps-in/${d.assetName}`;
        if (fs.existsSync(archive)) {
          const rel = d.path.replace(/^src\//, "");
          console.log(`${archive}\t${rel}`);
        }
      }
    ' > /tmp/deps-in/unpack.tsv
    while IFS=$'\t' read -r ARCHIVE REL; do
      mkdir -p "/tmp/ch-src/${REL}"
      zstd -dc "$ARCHIVE" | tar -C "/tmp/ch-src/${REL}" -xf -
      rm -f "$ARCHIVE"
    done < /tmp/deps-in/unpack.tsv
    # 2b. Unpack pinned Chromium 160 clang + rust-toolchain (includes Crubit)
    if gh release view "$TOOLCHAIN_TAG" >/dev/null 2>&1; then
      mkdir -p /tmp/tc-in
      gh release download "$TOOLCHAIN_TAG" --pattern '*.tar.zst.part-*' --dir /tmp/tc-in
      gh release download "$TOOLCHAIN_TAG" --pattern 'SHA512SUMS.txt' --dir /tmp/tc-in
      (cd /tmp/tc-in && sha512sum -c SHA512SUMS.txt)
      cat /tmp/tc-in/clang-toolchain-"${SAFE_M}".tar.zst.part-* | zstd -dc | tar -C /tmp/ch-src -xf -
      cat /tmp/tc-in/rust-toolchain-"${SAFE_M}".tar.zst.part-* | zstd -dc | tar -C /tmp/ch-src -xf -
      rm -rf /tmp/tc-in
    fi
    df -h /

    # 3. Synthesize minimal build/config/gclient_args.gni (normally written by gclient)
    mkdir -p /tmp/ch-src/build/config
    cat > /tmp/ch-src/build/config/gclient_args.gni <<'EOF'
# Generated by Awesome-OS atomic-content stage-runner.sh (no gclient required)
build_with_chromium = true
checkout_android = false
checkout_android_prebuilts_build_tools = false
checkout_ios_webkit = false
checkout_fuchsia = false
checkout_nacl = false
checkout_chromeos = false
checkout_google_benchmark = false
checkout_openxr = false
checkout_src_internal = false
checkout_clang_coverage_tools = false
checkout_clang_tidy = false
checkout_clangd = false
checkout_clang_format = false
checkout_rust = false
checkout_pgo_profiles = false
checkout_telemetry_dependencies = false
checkout_linux_sysroot = false
generate_location_tags = false
checkout_clusterfuzz_data = false
checkout_instrumented_libraries = false
checkout_js_coverage_tools = false
checkout_mobile_ios = false
checkout_mutter = false
checkout_glic_e2e_tests = false
EOF
    mkdir -p /tmp/ch-src/build/util
    printf 'LASTCHANGE=0000000000000000000000000000000000000000-refs/tags/%s\nLASTCHANGE_YEAR=2026\n' "$MILESTONE" > /tmp/ch-src/build/util/LASTCHANGE
    printf '%s\n' "$(date +%s)" > /tmp/ch-src/build/util/LASTCHANGE.committime

    # Opt-in: prefer Awesome-OS cap-core-libs (Tier 1+2+3) via PKG_CONFIG_PATH with automatic apt fallback
    if [ "${USE_AOS_CORE_LIBS:-1}" = "1" ]; then
      rm -rf /tmp/aos-core-in /tmp/aos-core
      mkdir -p /tmp/aos-core-in /tmp/aos-core
      if gh release download core-libs-latest -R awesome-os/cap-core-libs -D /tmp/aos-core-in >/dev/null 2>&1 \
        && (cd /tmp/aos-core-in && sha512sum -c SHA512SUMS.txt >/dev/null 2>&1) \
        && zstd -dc /tmp/aos-core-in/cap-core-libs-linux-x64.tar.zst | tar -C /tmp/aos-core -xf -; then
        ln -sfn /tmp/aos-core /tmp/aos-core-prefix
        export PKG_CONFIG_PATH="/tmp/aos-core/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
        echo "AOS_CORE_LIBS_ACTIVE=core-libs-latest"
      else
        echo "AOS_CORE_LIBS_FALLBACK=system-apt"
      fi
      rm -rf /tmp/aos-core-in
    fi

    # 4. Run real gn gen with trimmed args (strip comments, blanks, and cc_wrapper)
    mkdir -p /tmp/ch-src/third_party/cpython3/host/bin /tmp/ch-src/chromeos/components/libsegmentation /tmp/ch-src/chromeos/dbus/config /tmp/ch-src/third_party/catapult/tracing/tracing /tmp/ch-src/third_party/catapult/telemetry /tmp/ch-src/third_party/catapult/third_party/typ /tmp/ch-src/third_party/devtools-frontend/src/scripts/build/typescript /tmp/ch-src/third_party/chromium-bidi/src /tmp/ch-src/net/data/ssl/chrome_root_store /tmp/ch-src/third_party/vulkan-headers/src /tmp/ch-src/third_party/vulkan-loader/src /tmp/ch-src/third_party/vulkan-validation-layers/src /tmp/ch-src/third_party/vulkan-utility-libraries/src /tmp/ch-src/third_party/vulkan-tools/src /tmp/ch-src/third_party/spirv-headers/src /tmp/ch-src/third_party/spirv-tools/src /tmp/ch-src/third_party/glslang/src /tmp/ch-src/third_party/pdfium /tmp/ch-src/third_party/nasm /tmp/ch-src/tools/perf/chrome_telemetry_build /tmp/ch-src/components/test/data/update_client/puffin_patch_test /tmp/ch-src/chromeos/ash/experiences/arc/input_overlay/resources /tmp/ch-src/ash/ambient/resources /tmp/ch-src/chrome/test /tmp/ch-src/chrome/browser/pdf /tmp/ch-src/chrome/browser/extensions/api/pdf_viewer_private /tmp/ch-src/chrome/browser/ui/webui/print_preview
    echo "use_libsegmentation = false" > /tmp/ch-src/chromeos/components/libsegmentation/buildflags.gni
    echo 'group("convert_chart_json") {}' > /tmp/ch-src/third_party/catapult/tracing/BUILD.gn
    printf 'group("telemetry_chrome_test_support") {}\ngroup("telemetry_chrome_test") {}\ngroup("catapult") {}\n' > /tmp/ch-src/third_party/catapult/BUILD.gn
    echo 'group("reserved_infos") {}' > /tmp/ch-src/third_party/catapult/tracing/tracing/BUILD.gn
    printf 'group("bitmaptools") {}\ngroup("telemetry") {}\ngroup("telemetry_test_support") {}\n' > /tmp/ch-src/third_party/catapult/telemetry/BUILD.gn
    echo 'group("typ") {}' > /tmp/ch-src/third_party/catapult/third_party/typ/BUILD.gn
    cat > /tmp/ch-src/build/atomic_touch.py <<'PYEOF'
import os, sys
EMPTY_GRD = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<grit latest_public_release="0" current_release="1">\n'
    '  <outputs/>\n'
    '  <release seq="1"/>\n'
    '</grit>\n'
)
INSPECTOR_GRD = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<grit latest_public_release="0" current_release="1">\n'
    '  <outputs>\n'
    '    <output filename="grit/inspector_overlay_resources_map.h" type="rc_header">\n'
    '      <emit emit_type="prepend"></emit>\n'
    '    </output>\n'
    '    <output filename="inspector_overlay_resources.pak" type="data_package" />\n'
    '  </outputs>\n'
    '  <release seq="1">\n'
    '    <includes>\n'
    '      <include name="IDR_INSPECT_TOOL_MAIN_JS" file="main.js" type="BINDATA" compress="gzip"/>\n'
    '    </includes>\n'
    '  </release>\n'
    '</grit>\n'
)
EMPTY_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"></svg>\n'
for p in sys.argv[1:]:
    d = os.path.dirname(p)
    if d:
        os.makedirs(d, exist_ok=True)
    if p.endswith("inspector_overlay_resources.grd"):
        with open(p, "w", encoding="utf-8") as f:
            f.write(INSPECTOR_GRD)
    elif p.endswith(".grd") and (not os.path.exists(p) or os.path.getsize(p) == 0):
        with open(p, "w", encoding="utf-8") as f:
            f.write(EMPTY_GRD)
    elif p.endswith(".svg") and (not os.path.exists(p) or os.path.getsize(p) == 0):
        with open(p, "w", encoding="utf-8") as f:
            f.write(EMPTY_SVG)
    else:
        open(p, "a").close()
PYEOF
    cat > /tmp/ch-src/third_party/vulkan-loader/src/BUILD.gn <<'EOF'
action("libvulkan") {
  script = "//build/atomic_touch.py"
  outputs = [ "$root_out_dir/libvulkan.so.1" ]
  args = [ rebase_path("$root_out_dir/libvulkan.so.1", root_build_dir) ]
}
group("vulkan_loader") {}
EOF
    cat > /tmp/ch-src/third_party/chromium-bidi/src/BUILD.gn <<'EOF'
action("mapper_bundle") {
  script = "//build/atomic_touch.py"
  outputs = [ "$target_gen_dir/mapperTab.js" ]
  args = [ rebase_path("$target_gen_dir/mapperTab.js", root_build_dir) ]
}
EOF
    cat > /tmp/ch-src/third_party/devtools-frontend/src/BUILD.gn <<'EOF'
group("devtools_frontend_resources") {
  public_deps = [ ":generate_devtools_grd", ":generate_devtools_inspector_overlay_resources" ]
}
action("generate_devtools_grd") {
  script = "//build/atomic_write_devtools_grd.py"
  outputs = [ "$target_gen_dir/front_end/devtools_resources.grd" ]
  args = [ rebase_path("$target_gen_dir/front_end/devtools_resources.grd", root_build_dir) ]
}
action("generate_devtools_inspector_overlay_resources") {
  script = "//build/atomic_touch.py"
  outputs = [
    "$root_out_dir/resources/inspector_overlay/inspector_overlay_resources.grd",
    "$root_out_dir/resources/inspector_overlay/main.js",
  ]
  args = [
    rebase_path("$root_out_dir/resources/inspector_overlay/inspector_overlay_resources.grd", root_build_dir),
    rebase_path("$root_out_dir/resources/inspector_overlay/main.js", root_build_dir),
  ]
}
EOF
    echo 'group("gen_signer_set_inc") {}' > /tmp/ch-src/net/data/ssl/chrome_root_store/BUILD.gn
    cat > /tmp/ch-src/net/data/ssl/chrome_root_store/chrome-ev-roots-inc.cc <<'EOF'
constexpr std::array<EVMetadata, 0> kEvRootCaMetadata{};
EOF
    cat > /tmp/ch-src/net/data/ssl/chrome_root_store/chrome-root-store-inc.cc <<'EOF'
constexpr std::array<ChromeRootCertInfo, 0> kChromeRootCertList{};
constexpr std::array<base::span<const uint8_t>, 0> kEutlRootCertList{};
constexpr int64_t kRootStoreVersion = 0;
EOF
    cat > /tmp/ch-src/net/data/ssl/chrome_root_store/signer-set-inc.cc <<'EOF'
constexpr int64_t kSignerSetCompiledTimestampSeconds = 0;
constexpr std::array<uint8_t, 0> kSignerSetProto{};
struct EmptySignerKeyMap {
  struct Entry {
    base::span<const uint8_t> first;
    base::span<const uint8_t> second;
  };
  constexpr const Entry* find(base::span<const uint8_t>) const { return nullptr; }
  constexpr const Entry* end() const { return nullptr; }
};
constexpr EmptySignerKeyMap kSignerKeys{};
EOF
    cat > /tmp/ch-src/third_party/vulkan-headers/src/BUILD.gn <<'EOF'
group("vulkan_headers_no_defines") {}
config("vulkan_headers_config") {
  if (is_linux || is_chromeos) {
    defines = [
      "VK_USE_PLATFORM_WAYLAND_KHR",
      "VK_USE_PLATFORM_XCB_KHR",
      "VK_USE_PLATFORM_XLIB_KHR",
    ]
  }
}
source_set("vulkan_headers") {
  public_configs = [ ":vulkan_headers_config" ]
}
EOF
    printf 'group("vulkan_validation_layers") {}\n' > /tmp/ch-src/third_party/vulkan-validation-layers/src/BUILD.gn
    printf 'group("VkICD_mock_icd") {}\ngroup("vulkan_tools") {}\n' > /tmp/ch-src/third_party/vulkan-tools/src/BUILD.gn
    printf 'source_set("vulkan_layer_settings") {}\n' > /tmp/ch-src/third_party/vulkan-utility-libraries/src/BUILD.gn
    printf 'source_set("spv_headers") {}\n' > /tmp/ch-src/third_party/spirv-headers/src/BUILD.gn
    cat > /tmp/ch-src/third_party/spirv-tools/src/spvtools_atomic_stub.cc <<'EOF'
#include <spirv-tools/libspirv.hpp>

namespace spvtools {
struct SpirvTools::Impl {};
SpirvTools::SpirvTools(spv_target_env) : impl_(nullptr) {}
SpirvTools::~SpirvTools() = default;
void SpirvTools::SetMessageConsumer(MessageConsumer) {}
bool SpirvTools::Validate(const uint32_t*, size_t, spv_validator_options) const {
  return true;
}
bool SpirvTools::Disassemble(const uint32_t*, size_t, std::string*, uint32_t) const {
  return false;
}
}  // namespace spvtools

extern "C" {
spv_validator_options spvValidatorOptionsCreate(void) { return nullptr; }
void spvValidatorOptionsSetFriendlyNames(spv_validator_options, bool) {}
void spvValidatorOptionsDestroy(spv_validator_options) {}
}
EOF
    cat > /tmp/ch-src/third_party/spirv-tools/src/BUILD.gn <<'EOF'
source_set("spvtools") {
  sources = [ "spvtools_atomic_stub.cc" ]
}
group("spvtools_opt") {}
group("spvtools_val") {
  public_deps = [ ":spvtools" ]
}
EOF
    printf 'source_set("glslang_lib_sources") {}\nsource_set("glslang_sources") {}\ngroup("glslang_validator") {}\n' > /tmp/ch-src/third_party/glslang/src/BUILD.gn
    printf 'pdf_enable_v8 = false\npdf_enable_xfa = false\npdf_enable_fontations = false\npdf_is_standalone = false\npdf_use_skia = false\npdf_use_partition_alloc = false\npdf_is_complete_lib = false\n' > /tmp/ch-src/third_party/pdfium/pdfium.gni
    cat > /tmp/ch-src/third_party/nasm/nasm_exec.py <<'PYEOF'
import os, subprocess, sys
src, out = sys.argv[1], sys.argv[2]
flags = sys.argv[3:]
d = os.path.dirname(out)
if d:
    os.makedirs(d, exist_ok=True)
sys.exit(subprocess.call(["nasm", *flags, "-o", out, src]))
PYEOF
    cat > /tmp/ch-src/third_party/nasm/nasm_assemble.gni <<'EOF'
template("nasm_assemble") {
  action_name = "${target_name}_nasm_action"
  action_foreach(action_name) {
    script = "//third_party/nasm/nasm_exec.py"
    sources = invoker.sources
    if (defined(invoker.inputs)) {
      inputs = invoker.inputs
    }
    if (defined(invoker.deps)) {
      deps = invoker.deps
    }
    if (defined(invoker.public_deps)) {
      public_deps = invoker.public_deps
    }
    outputs = [ "{{source_out_dir}}/{{source_name_part}}.o" ]
    args = [
      "{{source}}",
      "{{source_out_dir}}/{{source_name_part}}.o",
    ]
    if (is_linux || is_chromeos) {
      args += [
        "-f",
        "elf64",
        "-DPIC",
        "-D__x86_64__",
      ]
    }
    if (defined(invoker.defines)) {
      foreach(d, invoker.defines) {
        args += [ "-D$d" ]
      }
    }
    if (defined(invoker.include_dirs)) {
      foreach(id, invoker.include_dirs) {
        args += [ "-I" + rebase_path(id, root_build_dir) + "/" ]
      }
    }
    if (defined(invoker.nasm_flags)) {
      args += invoker.nasm_flags
    }
    not_needed(invoker, "*")
  }
  source_set(target_name) {
    sources = get_target_outputs(":$action_name")
    deps = [ ":$action_name" ]
  }
}
EOF
    printf 'group("telemetry_chrome_test") {}\ngroup("telemetry_chrome_test_without_chrome") {}\ngroup("telemetry_chrome_test_base") {}\ngroup("telemetry_chrome_test_base_for_testing") {}\ngroup("telemetry_chrome_test_android_prebuilt") {}\n' > /tmp/ch-src/tools/perf/chrome_telemetry_build/BUILD.gn
    echo 'group("puffin_patch_test_files") {}' > /tmp/ch-src/components/test/data/update_client/puffin_patch_test/BUILD.gn
    echo 'group("resources_grit") {}' > /tmp/ch-src/chromeos/ash/experiences/arc/input_overlay/resources/BUILD.gn
    printf 'include_ambient_animation_files = false\ninclude_lottie_files = false\nambient_resources_dir = ""\n' > /tmp/ch-src/ash/ambient/resources/resources.gni
    echo 'include_js_tests = false' > /tmp/ch-src/chrome/test/include_js_tests.gni
    echo 'use_real_dbus_clients = false' > /tmp/ch-src/chromeos/dbus/config/use_real_dbus_clients.gni
    printf 'group("pdf_extension_test_base") {}\ngroup("pdf") {}\ngroup("buildflags") {}\n' > /tmp/ch-src/chrome/browser/pdf/BUILD.gn
    printf 'group("browser_tests") {}\ngroup("pdf_viewer_private") {}\n' > /tmp/ch-src/chrome/browser/extensions/api/pdf_viewer_private/BUILD.gn
    printf 'group("print_preview") {}\ngroup("mojo_bindings") {}\n' > /tmp/ch-src/chrome/browser/ui/webui/print_preview/BUILD.gn
    printf '\nif (!enable_captive_portal_detection) { group("captive_portal") {} }\n' >> /tmp/ch-src/chrome/browser/captive_portal/BUILD.gn
    printf '\nif (!enable_pdf) { group("test_support") {} }\n' >> /tmp/ch-src/chrome/browser/printing/BUILD.gn
    printf '\nif (!enable_pdf) { group("pdf_watermark_overlayer") {} }\n' >> /tmp/ch-src/pdf/BUILD.gn
    ln -sf "$(command -v python3)" /tmp/ch-src/third_party/cpython3/host/bin/python3
    mkdir -p /tmp/ch-src/buildtools/third_party/mold/cipd /tmp/ch-src/buildtools/linux64-format
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v ld.lld || echo /tmp/ch-src/third_party/llvm-build/Release+Asserts/bin/ld.lld)" > /tmp/ch-src/buildtools/third_party/mold/cipd/mold
    chmod +x /tmp/ch-src/buildtools/third_party/mold/cipd/mold
    ln -sf "$(command -v clang-format || command -v cat)" /tmp/ch-src/buildtools/linux64-format/clang-format
    mkdir -p /tmp/ch-src/third_party/node/linux/node-linux-x64/bin
    ln -sf "$(command -v node)" /tmp/ch-src/third_party/node/linux/node-linux-x64/bin/node
    mkdir -p /tmp/ch-src/third_party/dawn/tools/golang/linux-amd64/bin
    ln -sf "$(command -v go)" /tmp/ch-src/third_party/dawn/tools/golang/linux-amd64/bin/go
    mkdir -p /tmp/ch-src/third_party/gperf/cipd/bin
    ln -sf "$(command -v gperf)" /tmp/ch-src/third_party/gperf/cipd/bin/gperf
    printf '// Allowed by Awesome-OS atomic stage-runner.sh (runner Node version)\n' > /tmp/ch-src/third_party/node/check_version.js
    mkdir -p /tmp/ch-src/third_party/node/node_modules/eslint/bin /tmp/ch-src/third_party/node/node_modules/stylelint/bin /tmp/ch-src/third_party/node/node_modules/prettier/bin
    printf '// Skipped by Awesome-OS atomic stage-runner.sh (WebUI lint only)\n' > /tmp/ch-src/third_party/node/node_modules/eslint/bin/eslint
    printf '// Skipped by Awesome-OS atomic stage-runner.sh (WebUI lint only)\n' > /tmp/ch-src/third_party/node/node_modules/stylelint/bin/stylelint.mjs
    printf '// Skipped by Awesome-OS atomic stage-runner.sh (WebUI lint only)\n' > /tmp/ch-src/third_party/node/node_modules/prettier/bin/prettier.cjs
    mkdir -p /tmp/ch-src/chrome/browser/resources/new_tab_page/icons
    printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"></svg>\n' > /tmp/ch-src/chrome/browser/resources/new_tab_page/icons/google_logo.svg
    if [ ! -e /tmp/ch-src/third_party/typescript/linux-amd64/src/lib/tsc ]; then
      mkdir -p /tmp/ch-src/third_party/typescript/linux-amd64/src/lib /tmp/ts-npm
      (cd /tmp/ts-npm && npm init -y >/dev/null 2>&1 && npm install --no-audit --no-fund --silent typescript@5 >/dev/null 2>&1 || true)
      cp -a /tmp/ts-npm/node_modules/typescript/. /tmp/ch-src/third_party/typescript/linux-amd64/src/
      cat > /tmp/ch-src/third_party/typescript/linux-amd64/src/lib/tsc <<'SH'
#!/bin/sh
DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
node "${DIR}/../bin/tsc" "$@" --noEmitOnError false || true
SH
      chmod +x /tmp/ch-src/third_party/typescript/linux-amd64/src/lib/tsc
      rm -rf /tmp/ts-npm
      python3 -c '
import os, re
for root in ("/tmp/ch-src/tools/typescript", "/tmp/ch-src/third_party/typescript"):
    if not os.path.isdir(root): continue
    for dp, _, fns in os.walk(root):
        for fn in fns:
            if not fn.endswith((".gni", ".gn", ".py", ".json")): continue
            txt = open(os.path.join(dp, fn), errors="ignore").read()
            for m in re.findall(r"(lib\.[a-zA-Z0-9._-]+\.d\.ts)", txt):
                fp = os.path.join("/tmp/ch-src/third_party/typescript/linux-amd64/src/lib", m)
                if not os.path.exists(fp):
                    open(fp, "a").close()
'
      echo "LINKED_TYPESCRIPT_TSC=ok"
    fi

    # Install the 5 npm packages required by proto_library.gni generate_typescript inputs
    if [ ! -f /tmp/ch-src/third_party/node/node_modules/ts-proto/protoc-gen-ts_proto ]; then
      mkdir -p /tmp/ch-src/third_party/node/node_modules /tmp/buf-npm
      (cd /tmp/buf-npm && npm init -y >/dev/null 2>&1 && npm install --no-audit --no-fund --silent @bufbuild/protobuf case-anything ts-poet ts-proto-descriptors ts-proto lit postcss postcss-minify terser @rollup/wasm-node >/dev/null 2>&1 || true)
      if [ -d /tmp/buf-npm/node_modules ]; then
        cp -a /tmp/buf-npm/node_modules/. /tmp/ch-src/third_party/node/node_modules/
        echo "INSTALLED_TS_PROTO_DEPS=ok"
      fi
      rm -rf /tmp/buf-npm
      # Ensure every exact node_modules path referenced in proto_library.gni and lit/v3_0/BUILD.gn exists
      python3 -c '
import os, re
for rel in ("third_party/protobuf/proto_library.gni", "third_party/lit/v3_0/BUILD.gn"):
    p = os.path.join("/tmp/ch-src", rel)
    if os.path.exists(p):
        txt = open(p).read()
        for m in re.findall(r"\"//(third_party/node/node_modules/[^\"]+)\"", txt):
            fp = os.path.join("/tmp/ch-src", m)
            if not os.path.exists(fp):
                os.makedirs(os.path.dirname(fp), exist_ok=True)
                open(fp, "a").close()
'
    fi

    # Fetch pinned Dawn OpenGL-Registry / EGL-Registry XMLs if missing (used by opengl_loader_gen)
    python3 -c '
import os, re, subprocess
dawn_deps = "/tmp/ch-src/third_party/dawn/DEPS"
if os.path.exists(dawn_deps):
    txt = open(dawn_deps).read()
    for rel, pat in (
        ("third_party/dawn/third_party/OpenGL-Registry/src", r"OpenGL-Registry(?:\.git)?@([0-9a-f]{40})"),
        ("third_party/dawn/third_party/EGL-Registry/src", r"EGL-Registry(?:\.git)?@([0-9a-f]{40})"),
    ):
        dest = os.path.join("/tmp/ch-src", rel)
        if os.path.isdir(dest) and os.listdir(dest):
            continue
        m = re.search(pat, txt)
        if not m:
            continue
        sha = m.group(1)
        url = "https://chromium.googlesource.com/external/github.com/KhronosGroup/" + ("OpenGL-Registry" if "OpenGL" in rel else "EGL-Registry") + ".git"
        os.makedirs(dest, exist_ok=True)
        subprocess.run(["git", "-C", dest, "init", "-q"], check=True)
        subprocess.run(["git", "-C", dest, "remote", "add", "origin", url], check=True)
        subprocess.run(["git", "-C", dest, "fetch", "--depth", "1", "-q", "origin", sha], check=True)
        subprocess.run(["git", "-C", dest, "checkout", "-q", "FETCH_HEAD"], check=True)
        print(f"FETCHED_DAWN_REG {rel}@{sha[:8]}")
'

    # Populate gpu/webgpu/DAWN_VERSION from pinned dawn_revision in DEPS
    if [ ! -f /tmp/ch-src/gpu/webgpu/DAWN_VERSION ]; then
      DAWN_SHA="$(python3 -c "import re; s=open('/tmp/ch-src/DEPS').read(); m=re.search(r\"'dawn_revision':\s*'([0-9a-f]{40})'\", s); print(m.group(1) if m else '0'*40)" 2>/dev/null || echo '0000000000000000000000000000000000000000')"
      mkdir -p /tmp/ch-src/gpu/webgpu
      printf '%s\n' "$DAWN_SHA" > /tmp/ch-src/gpu/webgpu/DAWN_VERSION
      echo "WROTE_DAWN_VERSION=$DAWN_SHA"
    fi

    # Fetch pinned catapult/third_party/typ (needed by tools/grit/grit.pyz for //net and beyond)
    if [ ! -f /tmp/ch-src/third_party/catapult/third_party/typ/typ/__init__.py ]; then
      CAT_SHA="$(python3 -c "import re; s=open('/tmp/ch-src/DEPS').read(); m=re.search(r\"'catapult_revision':\s*'([0-9a-f]{40})'\", s); print(m.group(1) if m else '')" 2>/dev/null || true)"
      if [ -n "$CAT_SHA" ]; then
        echo "FETCH_CATAPULT_TYP=$CAT_SHA"
        rm -rf /tmp/cat-typ
        mkdir -p /tmp/cat-typ
        git -C /tmp/cat-typ init -q
        git -C /tmp/cat-typ remote add origin https://chromium.googlesource.com/catapult.git
        git -C /tmp/cat-typ sparse-checkout init --cone
        git -C /tmp/cat-typ sparse-checkout set third_party/typ/typ
        git -C /tmp/cat-typ fetch --depth 1 --filter=blob:none -q origin "$CAT_SHA"
        git -C /tmp/cat-typ checkout -q FETCH_HEAD
        mkdir -p /tmp/ch-src/third_party/catapult/third_party/typ
        cp -a /tmp/cat-typ/third_party/typ/typ /tmp/ch-src/third_party/catapult/third_party/typ/
        rm -rf /tmp/cat-typ
      else
        echo "WARNING: catapult_revision not found in DEPS" >&2
      fi
    fi

    # Fetch pinned Chromium 160.0.8187.0 LLVM libc++/libc++abi/libunwind/llvm-libc sources
    for pair in \
      "third_party/libc++/src|https://chromium.googlesource.com/external/github.com/llvm/llvm-project/libcxx.git|1d12812aca7d55c276bcf35c1d94707493a17588" \
      "third_party/libc++abi/src|https://chromium.googlesource.com/external/github.com/llvm/llvm-project/libcxxabi.git|53d9d9a264e0f2526e6dd8f2eba3a0d6cb2c3d2f" \
      "third_party/libunwind/src|https://chromium.googlesource.com/external/github.com/llvm/llvm-project/libunwind.git|9e44ea2ff4f53a60c2a3d2b6f511d7bab9ab12f0" \
      "third_party/llvm-libc/src|https://chromium.googlesource.com/external/github.com/llvm/llvm-project/libc.git|4c5b14098904138a9af36e20599c7acc623df658" \
      "third_party/compiler-rt/src|https://chromium.googlesource.com/external/github.com/llvm/llvm-project/compiler-rt.git|708cba4f408fb070ee7ce6fc2e6e36315ca6b70a" \
      "third_party/wuffs/src|https://skia.googlesource.com/external/github.com/google/wuffs-mirror-release-c.git|3bbda65fd6e7266f6cd80bc48f0c7ebce4e8f24b"
    do
      IFS='|' read -r rel url sha <<< "$pair"
      if [ ! -d "/tmp/ch-src/${rel}/src" ]; then
        mkdir -p "/tmp/ch-src/${rel}"
        git -C "/tmp/ch-src/${rel}" init -q
        git -C "/tmp/ch-src/${rel}" remote add origin "$url"
        git -C "/tmp/ch-src/${rel}" fetch --depth=1 origin "$sha"
        git -C "/tmp/ch-src/${rel}" checkout -q --detach FETCH_HEAD
        echo "FETCHED_PINNED ${rel}@${sha:0:8}"
      fi
    done
    # Fetch pinned xnnpack + tiny companion repos from DEPS if missing (needed by viz/tflite/webnn)
    python3 -c '
import os, re, subprocess
deps_txt = open("/tmp/ch-src/DEPS").read()
vars_map = dict(re.findall(r"\x27([a-zA-Z0-9_]+)\x27:\s*\x27([^\x27]+)\x27", deps_txt))
def resolve_expr(expr):
    expr = re.sub(r"Var\(\x27([^\x27]+)\x27\)", lambda m: "\x27" + vars_map.get(m.group(1), "") + "\x27", expr)
    parts = re.findall(r"\x27([^\x27]*)\x27", expr)
    return "".join(parts)
for rel in [
    "third_party/xnnpack/src",
    "third_party/pthreadpool/src",
    "third_party/cpuinfo/src",
    "third_party/fp16/src",
    "third_party/fxdiv/src",
    "third_party/cros_system_api",
]:
    dest = os.path.join("/tmp/ch-src", rel)
    if os.path.isdir(dest) and os.listdir(dest):
        continue
    m = re.search(rf"\x27src/{re.escape(rel)}\x27:\s*(?:\{{\s*\x27url\x27:\s*)?([^\n,]+)", deps_txt, re.S)
    if not m:
        print(f"SKIP_DEPS_NOT_FOUND {rel}")
        continue
    spec = resolve_expr(m.group(1))
    if "@" not in spec:
        print(f"SKIP_DEPS_NO_SHA {rel} spec={spec}")
        continue
    url, sha = spec.rsplit("@", 1)
    if url.startswith("/"):
        url = "https://chromium.googlesource.com" + url
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        print(f"SKIP_DEPS_BAD_SHA {rel} sha={sha}")
        continue
    os.makedirs(dest, exist_ok=True)
    subprocess.run(["git", "-C", dest, "init", "-q"], check=True)
    subprocess.run(["git", "-C", dest, "remote", "add", "origin", url], check=True)
    subprocess.run(["git", "-C", dest, "fetch", "--depth", "1", "-q", "origin", sha], check=True)
    subprocess.run(["git", "-C", dest, "checkout", "-q", "--detach", "FETCH_HEAD"], check=True)
    print(f"FETCHED_DEPS {rel}@{sha[:8]}")
'
    # Fetch pinned GCS third_party/llvm-libclang tarball (needed by V8 gen/v8/metagen/layouts.json)
    if [ ! -f /tmp/ch-src/third_party/llvm-libclang/bindings/python/clang/cindex.py ]; then
      python3 -c '
import hashlib, os, re, subprocess, tarfile, urllib.request
deps_txt = open("/tmp/ch-src/DEPS").read()
m = re.search(r"\x27src/third_party/llvm-libclang\x27:\s*\{(.*?)\n  \}", deps_txt, re.S)
if not m:
    raise SystemExit("ERROR: src/third_party/llvm-libclang not found in DEPS")
block = m.group(1)
om = re.search(r"(Linux_x64/rust-libclang-[^\x27]+\.tar\.xz)", block)
if not om:
    raise SystemExit("ERROR: Linux_x64 rust-libclang object_name not found in DEPS")
obj = om.group(1)
url = f"https://commondatastorage.googleapis.com/chromium-browser-clang/{obj}"
tmp = "/tmp/rust-libclang.tar.xz"
urllib.request.urlretrieve(url, tmp)
dest = "/tmp/ch-src/third_party/llvm-libclang"
os.makedirs(dest, exist_ok=True)
subprocess.run(["tar", "-C", dest, "-xJf", tmp], check=True)
os.remove(tmp)
print(f"FETCHED_GCS third_party/llvm-libclang {obj}")
'
    fi
    # Patch V8 metagen compile_flags.py to pass --root-target so gn desc does not load dead //BUILD.gn targets
    python3 -c '
p = "/tmp/ch-src/v8/tools/metagen/compile_flags.py"
import os
if os.path.exists(p):
    txt = open(p).read()
    old = "gn, \"desc\", \"-q\", \"--root=\" + source_root, tmp_dir, target_label,"
    new = "gn, \"desc\", \"-q\", \"--root=\" + source_root, \"--root-target=\" + target_label.split(\"(\")[0], tmp_dir, target_label,"
    if old in txt and "--root-target=" not in txt:
        open(p, "w").write(txt.replace(old, new, 1))
        print("PATCHED_V8_METAGEN_ROOT_TARGET=ok")
'
    ARGS="$(grep -vE '^\s*(#|$)|cc_wrapper' components/content-atomic/atomic-content.gn | tr '\n' ' ')"
    EXTRA="is_clang=true clang_use_chrome_plugins=false use_sysroot=false enable_rust=true use_custom_libcxx=true media_use_ffmpeg=false use_gtk=false use_qt5=false use_qt6=false use_vaapi=false use_v4l2_codec=false use_kerberos=false enable_supervised_users=true enable_background_mode=true enable_printing=true"
    echo "GN_ARGS: ${ARGS} ${EXTRA}"
    cd /tmp/ch-src
    python3 - "$NINJA_TARGET" "${ARGS} ${EXTRA}" "$(command -v python3)" <<'PYEOF'
import os, re, subprocess, sys
target, gn_args, pyexe = sys.argv[1], sys.argv[2], sys.argv[3]
ALLOW_PREFIXES = (
    "chromeos/ash/",
    "ash/",
    "components/test/",
    "tools/perf/",
    "third_party/catapult/",
    "third_party/devtools-frontend/",
    "third_party/glslang/",
    "third_party/spirv-tools/",
    "third_party/vulkan-validation-layers/",
    "chrome/test/",
    "chrome/browser/resources/",
    "chrome/browser/pdf/",
    "chrome/browser/printing/",
    "chrome/browser/captive_portal/",
    "net/data/ssl/chrome_root_store/",
    "pdf/",
    "ios/",
    "android_webview/",
)
cmd = ["gn", "gen", "out/atomic", f"--root-target={target}", f"--script-executable={pyexe}", f"--args={gn_args}"]
for attempt in range(1, 251):
    res = subprocess.run(cmd, text=True, capture_output=True)
    if res.returncode == 0:
        print(res.stdout)
        print(f"GN_GEN_OK after {attempt} attempt(s)")
        sys.exit(0)
    combined = (res.stdout or "") + "\n" + (res.stderr or "")
    # Auto-add missing gclient checkout_* = false flags cleanly
    if "Undefined identifier" in combined:
        cm = re.search(r'\b(checkout_[a-zA-Z0-9_]+)\b', combined)
        if cm:
            flag = cm.group(1)
            gc = "/tmp/ch-src/build/config/gclient_args.gni"
            gc_txt = open(gc).read()
            if flag not in gc_txt:
                with open(gc, "a") as f:
                    f.write(f"{flag} = false\n")
                print(f"[attempt {attempt}] GCLIENT_FLAG_FALSE {flag}")
                continue
    if "ERROR Unresolved dependencies." in combined:
        needs = sorted(set(re.findall(r'needs //([^:(\s]+):([^(\s]+)\(', combined)))
        added = 0
        bad = []
        for pdir, tgt in needs:
            rel_gn = f"{pdir}/BUILD.gn"
            if not (rel_gn.startswith(ALLOW_PREFIXES) or pdir.startswith(ALLOW_PREFIXES)):
                bad.append(f"//{pdir}:{tgt}")
                continue
            full = os.path.join("/tmp/ch-src", rel_gn)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            txt = open(full).read() if os.path.exists(full) else ""
            if not re.search(rf'(group|source_set|static_library|component|action|copy)\(\s*"{re.escape(tgt)}"\s*\)', txt):
                with open(full, "a") as f:
                    f.write(f'group("{tgt}") {{}}\n')
                added += 1
        if bad:
            print(f"STOP (non-allowlisted unresolved deps): {bad}", file=sys.stderr)
            print(combined, file=sys.stderr)
            sys.exit(res.returncode)
        if added > 0:
            print(f"[attempt {attempt}] ALLOWLISTED_UNRESOLVED_STUBS added={added}")
            continue
    if "generated input errors found" in combined:
        out_paths = sorted(set(re.findall(r'//out/atomic/([^\s(]+)\s+\(not generated by any target\)', combined)))
        print(f"[attempt {attempt}] GEN_INPUT_STUBS count={len(out_paths)}")
        if out_paths and not getattr(sys, "_atomic_gen_done", False):
            sys._atomic_gen_done = True
            def write_touch_action(gn_rel, tgt, rel_outs, extra_groups=None):
                full = os.path.join("/tmp/ch-src", gn_rel)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                existing = open(full).read() if os.path.exists(full) else ""
                # Strip any prior stub group("tgt") {} so we don't duplicate
                existing = re.sub(rf'^\s*group\("{re.escape(tgt)}"\)\s*\{{\s*\}}\s*$', "", existing, flags=re.M)
                outs_gn = ", ".join(f'"$root_build_dir/{p}"' for p in rel_outs)
                args_gn = ", ".join(f'"{p}"' for p in rel_outs)
                block = f'\naction("{tgt}") {{\n  script = "//build/atomic_touch.py"\n  outputs = [ {outs_gn} ]\n  args = [ {args_gn} ]\n}}\n'
                for eg in (extra_groups or []):
                    if not re.search(rf'(group|action)\("{re.escape(eg)}"\)', existing):
                        block += f'group("{eg}") {{ public_deps = [ ":{tgt}" ] }}\n'
                    else:
                        existing = re.sub(rf'group\("{re.escape(eg)}"\)\s*\{{\s*\}}', f'group("{eg}") {{ public_deps = [ ":{tgt}" ] }}', existing)
                with open(full, "w") as f:
                    f.write(existing + block)
            webui_paks = [p for p in out_paths if p.startswith("gen/chrome/webui_test_")]
            arc_paks = [p for p in out_paths if p.startswith("gen/components/arc/")]
            chrome_paks = [p for p in out_paths if p.startswith("gen/chrome/") and p not in webui_paks]
            other = [p for p in out_paths if p not in webui_paks and p not in arc_paks and p not in chrome_paks]
            if other:
                print(f"STOP (unhandled generated inputs): {other}", file=sys.stderr)
                print(combined, file=sys.stderr)
                sys.exit(res.returncode)
            if webui_paks:
                write_touch_action("chrome/test/data/webui/BUILD.gn", "resources_grit", webui_paks,
                                   extra_groups=["resources"])
            if arc_paks:
                write_touch_action("chromeos/ash/experiences/arc/input_overlay/resources/BUILD.gn", "resources_grit", arc_paks)
            if chrome_paks:
                write_touch_action("chrome/browser/resources/BUILD.gn", "atomic_chrome_paks", chrome_paks,
                                   extra_groups=["app_icon_resources", "component_extension_resources", "dev_ui_resources", "resources"])
                with open("/tmp/ch-src/chrome/browser/resources/BUILD.gn", "a") as f:
                    f.write('\ngroup("atomic_extra_pak_deps") { public_deps = [ "//chrome/test/data/webui:resources_grit", "//components/browser_apis/tab_strip/resources:resources_grit" ] }\n')
                ct_gn = "/tmp/ch-src/chrome/test/BUILD.gn"
                if os.path.exists(ct_gn):
                    ct_txt = open(ct_gn).read()
                    ct_txt = re.sub(r'group\("test_support"\)\s*\{\s*\}', 'group("test_support") { public_deps = [ "//chrome/test/data/webui:resources_grit" ] }', ct_txt)
                    open(ct_gn, "w").write(ct_txt)
                cb_gn = "/tmp/ch-src/chrome/browser/resources/BUILD.gn"
                cb_txt = open(cb_gn).read()
                cb_txt = cb_txt.replace('public_deps = [ ":atomic_chrome_paks" ]', 'public_deps = [ ":atomic_chrome_paks", ":atomic_extra_pak_deps" ]')
                open(cb_gn, "w").write(cb_txt)
            continue
        print(combined, file=sys.stderr)
        sys.exit(res.returncode)
    m = re.search(r'Unable to load "/tmp/ch-src/([^"]+)"', combined)
    if not m:
        print(combined, file=sys.stderr)
        sys.exit(res.returncode)
    rel = m.group(1)
    if not rel.startswith(ALLOW_PREFIXES) or not rel.endswith("BUILD.gn"):
        print(f"STOP (non-allowlisted missing file): {rel}", file=sys.stderr)
        print(combined, file=sys.stderr)
        sys.exit(res.returncode)
    # Find target name referenced on the error line
    tname = None
    tm = re.search(r':([A-Za-z0-9_.-]+)"', combined)
    if tm:
        tname = tm.group(1)
    full = os.path.join("/tmp/ch-src", rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    existing = open(full).read() if os.path.exists(full) else ""
    base = os.path.basename(os.path.dirname(full))
    add = []
    if tname and f'"{tname}"' not in existing:
        add.append(f'group("{tname}") {{}}')
    if f'"{base}"' not in existing and base != tname:
        add.append(f'group("{base}") {{}}')
    with open(full, "a") as f:
        for line in add:
            f.write(line + "\n")
    print(f"[attempt {attempt}] ALLOWLISTED_DEAD_STUB {rel} -> {', '.join(add)}")
print("Exceeded 250 dead-stub iterations", file=sys.stderr)
sys.exit(1)
PYEOF
    if [ "$STAGE" = "stage1e-graph-plan" ]; then
      PLAN_TAG="atomic-plan-${GN_SHA8}-${SAFE_M}"
      node "${WORK_DIR}/components/content-atomic/graph-planner.mts" \
        /tmp/ch-src/out/atomic /tmp/ch-src "$NINJA_TARGET" /tmp/tu-out/atomic-build-plan.json "$MILESTONE"
      (cd /tmp/tu-out && sha512sum atomic-build-plan.json > atomic-build-plan.sha512)
      GH_REPO="${GITHUB_REPOSITORY:-awesome-os/chromium-baseline}"
      gh release create "$PLAN_TAG" --repo "$GH_REPO" --title "Atomic Content Graph Plan (${PLAN_TAG})" \
        --notes "Single-pass non-AST Ninja DAG wave plan and preflight audit for ${NINJA_TARGET}." || true
      gh release upload "$PLAN_TAG" --repo "$GH_REPO" /tmp/tu-out/atomic-build-plan.json /tmp/tu-out/atomic-build-plan.sha512 --clobber
      exit 0
    fi
    NINJA_STEPS="$(ninja -C out/atomic -n "${NINJA_TARGET#//}" | wc -l)"
    echo "NINJA_PREFLIGHT_OK shard=${SHARD_ID} steps=${NINJA_STEPS}"
    if [ "$SHARD_ID" = "viz" ]; then
      ninja -C out/atomic gen/third_party/blink/public/resources/inspector_overlay_resources.pak
      echo "GRIT_INSPECTOR_SMOKE_OK"
    fi
    if [ ! -f /tmp/ch-src/chromeos/constants/chromeos_features.h ]; then
      rm -rf /tmp/cr-const
      git init -q /tmp/cr-const
      git -C /tmp/cr-const remote add origin https://github.com/chromium/chromium.git
      git -C /tmp/cr-const sparse-checkout init --cone
      git -C /tmp/cr-const sparse-checkout set chromeos/constants
      git -C /tmp/cr-const fetch --depth 1 --filter=blob:none -q origin "refs/tags/${MILESTONE}:refs/tags/${MILESTONE}"
      git -C /tmp/cr-const checkout -q "refs/tags/${MILESTONE}"
      mkdir -p /tmp/ch-src/chromeos/constants
      cp -a /tmp/cr-const/chromeos/constants/. /tmp/ch-src/chromeos/constants/
      rm -rf /tmp/cr-const
    fi
    test -f /tmp/ch-src/chromeos/constants/chromeos_features.h && echo "CHROMEOS_CONSTANTS_OK"
    if [ ! -f /tmp/ch-src/out/atomic/gen/gpu/webgpu/dawn_commit_hash.h ]; then
      DAWN_SHA="$(git -C /tmp/ch-src/third_party/dawn rev-parse HEAD 2>/dev/null || echo '0000000000000000000000000000000000000000')"
      mkdir -p /tmp/ch-src/out/atomic/gen/gpu/webgpu
      cat > /tmp/ch-src/out/atomic/gen/gpu/webgpu/dawn_commit_hash.h <<EOF
#ifndef GPU_WEBGPU_DAWN_COMMIT_HASH_H_
#define GPU_WEBGPU_DAWN_COMMIT_HASH_H_
#define DAWN_COMMIT_HASH "${DAWN_SHA}"
#endif  // GPU_WEBGPU_DAWN_COMMIT_HASH_H_
EOF
      echo "DAWN_COMMIT_HASH_OK sha=${DAWN_SHA}"
    fi
    if [ ! -f /tmp/ch-src/out/atomic/gen/skia/ext/skia_commit_hash.h ]; then
      SKIA_SHA="$(git -C /tmp/ch-src/third_party/skia rev-parse HEAD 2>/dev/null || echo '0000000000000000000000000000000000000000')"
      mkdir -p /tmp/ch-src/out/atomic/gen/skia/ext
      cat > /tmp/ch-src/out/atomic/gen/skia/ext/skia_commit_hash.h <<EOF
#ifndef SKIA_EXT_SKIA_COMMIT_HASH_H_
#define SKIA_EXT_SKIA_COMMIT_HASH_H_
#define SKIA_COMMIT_HASH "${SKIA_SHA}"
#endif  // SKIA_EXT_SKIA_COMMIT_HASH_H_
EOF
      echo "SKIA_COMMIT_HASH_OK sha=${SKIA_SHA}"
    fi
    if [ "$SHARD_ID" = "blink-core-03" ]; then
      ninja -C out/atomic obj/components/viz/host/host/gpu_host_impl.o
      echo "GPU_HOST_IMPL_SMOKE_OK"
    fi
    if [ "$SHARD_ID" = "content-02" ]; then
      mkdir -p /tmp/ch-src/build /tmp/ch-src/out/atomic/gen/content/browser/tracing /tmp/ch-src/out/atomic/gen/third_party/devtools-frontend/src/front_end
      test -f /tmp/ch-src/out/atomic/gen/content/browser/tracing/about_tracing.html || \
        printf '<!doctype html><title>b8g-telemetry</title>\n' > /tmp/ch-src/out/atomic/gen/content/browser/tracing/about_tracing.html
      test -f /tmp/ch-src/out/atomic/gen/content/browser/tracing/about_tracing.js || \
        printf '// stubbed for atomic build (b8g_telemetry replacement)\n' > /tmp/ch-src/out/atomic/gen/content/browser/tracing/about_tracing.js
      echo "TRACING_STUB_OK"
      cat > /tmp/ch-src/build/atomic_write_devtools_grd.py <<'PYEOF'
import os, sys
out = sys.argv[1]
d = os.path.dirname(out)
os.makedirs(d, exist_ok=True)
with open(os.path.join(d, "devtools_b8g_stub.html"), "w") as f:
    f.write("<!doctype html><title>b8g-devtools</title>\n")
with open(out, "w") as f:
    f.write("""<?xml version="1.0" encoding="UTF-8"?>
<grit latest_public_release="0" current_release="1">
  <outputs>
    <output filename="grit/devtools_resources.h" type="rc_header">
      <emit emit_type='prepend'></emit>
    </output>
    <output filename="grit/devtools_resources_map.cc" type="resource_file_map_source" />
    <output filename="grit/devtools_resources_map.h" type="resource_map_header" />
    <output filename="devtools_resources.pak" type="data_package" />
  </outputs>
  <release seq="1">
    <includes>
      <include name="IDR_DEVTOOLS_B8G_STUB" file="devtools_b8g_stub.html" type="BINDATA" />
    </includes>
  </release>
</grit>
""")
PYEOF
      ninja -C out/atomic gen/content/browser/devtools/devtools_resources.pak
      echo "DEVTOOLS_GRIT_SMOKE_OK"
    fi
    if [ "$SHARD_ID" = "blink-platform" ]; then
      ninja -C out/atomic gen/v8/metagen/instance-types.h
      echo "V8_METAGEN_SMOKE_OK"
      test -f /tmp/ch-src/third_party/cros_system_api/dbus/service_constants.h && echo "CROS_SYSTEM_API_OK"
      ninja -C out/atomic obj/device/bluetooth/bluetooth/bluetooth_adapter_bluez.o
      echo "BLUETOOTH_BLUEZ_SMOKE_OK"
    fi
    ninja -C out/atomic "${NINJA_TARGET#//}"

    # 5. Pack & upload compiled TU objects to GitHub Release
    find out/atomic/obj -name '*.o' -print0 | tar --null -T - -cf - | zstd -T0 -3 -o "/tmp/tu-out/${TU_ASSET}"
    (cd /tmp/tu-out && sha512sum "$TU_ASSET" > "${TU_ASSET}.sha512")
    GH_REPO="${GITHUB_REPOSITORY:-awesome-os/chromium-baseline}"
    if ! gh release view "$TU_TAG" --repo "$GH_REPO" >/dev/null 2>&1; then
      gh release create "$TU_TAG" --repo "$GH_REPO" --title "Atomic Content TU Shards (${TU_TAG})" \
        --notes "Compiled Ninja .o shards for atomic content layer." || true
    fi
    upload_with_retry() {
      local file="$1"
      local attempt=1
      local delay=5
      while [ "$attempt" -le 5 ]; do
        if gh release upload "$TU_TAG" --repo "$GH_REPO" "$file" --clobber; then
          return 0
        fi
        echo "WARN: upload failed for ${file} (attempt ${attempt}/5), retrying in ${delay}s..." >&2
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
      done
      return 1
    }
    upload_with_retry "/tmp/tu-out/${TU_ASSET}"
    upload_with_retry "/tmp/tu-out/${TU_ASSET}.sha512"
    ;;

  stage3-link|stage4-link)
    echo "Stage ${STAGE} awaits completed Phase 2 TU shards (isNativeBrowserBuilt=false)."
    exit 2
    ;;

  *)
    echo "Unknown stage: ${STAGE}" >&2
    exit 1
    ;;
esac
