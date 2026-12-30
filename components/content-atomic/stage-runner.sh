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
        onlyShard: process.argv[2] || null,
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
      const limit = Number(process.env.MAX_DEPS_PER_RUN || "20");
      const rows = m.deps.filter(d =>
        !d.repoUrl.includes("chrome-internal.googlesource.com") &&
        (only ? (d.path.includes(only) || d.category === only) : d.category !== "other") &&
        !existing.has(d.assetName)
      ).slice(0, limit);
      for (const r of rows) console.log([r.path, r.repoUrl, r.sha, r.assetName].join("\t"));
    ' "$SHARD" > /tmp/deps-meta/queue.tsv
    echo "Queued $(wc -l < /tmp/deps-meta/queue.tsv) public core deps for mirroring into ${DEPS_TAG}."
    while IFS=$'\t' read -r DPATH DURL DSHA DASSET; do
      [ -n "${DPATH:-}" ] || continue
      echo "Mirroring ${DPATH}@${DSHA:0:8} -> ${DASSET}"
      WORK="/tmp/dep-work"
      rm -rf "$WORK" && mkdir -p "$WORK"
      if git -C "$WORK" init -q && git -C "$WORK" remote add origin "$DURL" && git -C "$WORK" fetch --depth=1 origin "$DSHA" >/dev/null 2>&1; then
        git -C "$WORK" checkout -q --detach FETCH_HEAD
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

  stage2-tu|stage3-link|stage4-link)
    echo "Stage ${STAGE} requires gn + ninja + clang and synced ${DEPS_TAG} assets (currently planned in components/content-atomic/stage-shards.json; isNativeBrowserBuilt=false)."
    command -v gn >/dev/null 2>&1 || echo "MISSING_TOOL: gn"
    command -v ninja >/dev/null 2>&1 || echo "MISSING_TOOL: ninja"
    command -v clang >/dev/null 2>&1 || echo "MISSING_TOOL: clang"
    exit 2
    ;;

  *)
    echo "Unknown stage: ${STAGE}" >&2
    exit 1
    ;;
esac
