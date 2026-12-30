#!/usr/bin/env bash
set -euo pipefail

STAGE="${1:-plan}"
MILESTONE_INPUT="${2:-}"
DRY_RUN="${3:-true}"
SHARD="${4:-}"
TARGET_OS="${5:-linux-x64}"

MILESTONE="${MILESTONE_INPUT:-$(node -e "const l=require('./alignment/chromium-baseline-lock.json'); console.log(l.chromiumBaseline.milestone);")}"
SAFE_M="$(printf '%s' "$MILESTONE" | tr -c 'a-zA-Z0-9._-' '_')"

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
    TAG="atomic-src-${SAFE_M}"
    if gh release view "$TAG" >/dev/null 2>&1 && gh release view "$TAG" --json assets --jq '.assets[].name' | grep -qx 'SHA512SUMS.txt'; then
      echo "Already cached in GitHub Release ${TAG} — skipping fetch."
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
    tar -C /tmp/chromium-src --exclude=.git -cf - . | zstd -T0 -3 | split -b 1800M - "/tmp/out/${TAG}.tar.zst.part-"
    (cd /tmp/out && sha512sum "${TAG}.tar.zst.part-"* > SHA512SUMS.txt)
    rm -rf /tmp/chromium-src
    if ! gh release view "$TAG" >/dev/null 2>&1; then
      gh release create "$TAG" --title "Atomic Content Source Snapshot (${TAG})" \
        --notes "Sparse --depth=1 --filter=blob:none Chromium source snapshot chunked at <= 1.8 GiB."
    fi
    gh release upload "$TAG" /tmp/out/* --clobber
    ;;

  stage1b-deps)
    TAG="atomic-src-${SAFE_M}"
    if ! gh release view "$TAG" >/dev/null 2>&1; then
      TAG="atomic-src-${SAFE_M}_"
    fi
    mkdir -p /tmp/src-in /tmp/deps-out
    gh release download "$TAG" --pattern '*.tar.zst.part-*' --dir /tmp/src-in
    gh release download "$TAG" --pattern 'SHA512SUMS.txt' --dir /tmp/src-in
    (cd /tmp/src-in && sha512sum -c SHA512SUMS.txt)
    cat /tmp/src-in/"${TAG}".tar.zst.part-* | zstd -dc | tar -xOf - ./DEPS > /tmp/deps-out/DEPS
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
    gh release upload "$TAG" /tmp/deps-out/atomic-deps-manifest.json /tmp/deps-out/DEPS-MANIFEST.sha512 --clobber
    ;;

  *)
    echo "Unknown stage: ${STAGE}" >&2
    exit 1
    ;;
esac
