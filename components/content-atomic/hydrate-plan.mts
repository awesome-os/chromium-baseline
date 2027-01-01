/**
 * @file components/content-atomic/hydrate-plan.mts
 * @description Pure zero-dependency transitive upstream shard hydration planner
 * for Upgrade 1 so future `stage2-tu` shards hydrate prior `.o` + `gen/`
 * archives from GitHub Releases instead of recompiling them.
 *
 * Strictly `erasableSyntaxOnly: true`, zero npm dependencies, zero `node:*`.
 */

import {
  formatShardAssetName,
  validateStageConfig,
  type AtomicStageConfig,
  type AtomicStageShard,
} from './stage-manifest.mts';

/**
 * Tarballs at or below this size are treated as empty codegen outputs
 * (e.g., `core:all_generators` produces a 22 B empty `.tar.zst` archive).
 */
export const EMPTY_CODEGEN_MAX_BYTES = 64;

export interface AvailableReleaseAsset {
  readonly name: string;
  readonly sizeBytes?: number;
}

export interface HydrationEntry {
  readonly id: string;
  readonly assetName: string;
  readonly sha512AssetName: string;
  readonly hasSha512: boolean;
}

export interface HydrationPlan {
  readonly targetShardId: string;
  readonly tuReleaseTag: string;
  readonly orderedDeps: readonly string[];
  readonly toHydrate: readonly HydrationEntry[];
  readonly missingDeps: readonly string[];
  readonly emptyCodegenShards: readonly string[];
}

function collectOrderedDeps(
  byId: ReadonlyMap<string, AtomicStageShard>,
  targetShardId: string,
): string[] {
  const visited = new Set<string>();
  const ordered: string[] = [];

  function visit(id: string): void {
    const shard = byId.get(id)!;
    for (const depId of shard.dependsOn) {
      if (visited.has(depId)) continue;
      visited.add(depId);
      visit(depId);
      ordered.push(depId);
    }
  }

  visit(targetShardId);
  return ordered;
}

export function planHydrationClosure(
  config: AtomicStageConfig,
  targetShardId: string,
  gnSha8: string,
  milestone: string,
  availableAssets: readonly AvailableReleaseAsset[],
): HydrationPlan {
  validateStageConfig(config);

  const byId = new Map<string, AtomicStageShard>(
    config.shards.map((shard) => [shard.id, shard]),
  );
  if (!byId.has(targetShardId)) {
    throw new Error(`Unknown shard id: "${targetShardId}"`);
  }

  const normalizedGnSha8 = gnSha8.slice(0, 8).toLowerCase();
  const safeMilestone = milestone.replace(/[^a-zA-Z0-9._-]/g, '_');
  const tuReleaseTag = config.tuReleaseTagTemplate
    .replaceAll('{gnSha8}', normalizedGnSha8)
    .replaceAll('{milestone}', safeMilestone);

  const assetByName = new Map<string, AvailableReleaseAsset>();
  for (const asset of availableAssets) {
    assetByName.set(asset.name, asset);
  }

  const orderedDeps = collectOrderedDeps(byId, targetShardId);
  const toHydrate: HydrationEntry[] = [];
  const missingDeps: string[] = [];
  const emptyCodegenShards: string[] = [];

  for (const depId of orderedDeps) {
    const assetName = formatShardAssetName(depId, normalizedGnSha8, safeMilestone);
    const asset = assetByName.get(assetName);
    if (!asset) {
      missingDeps.push(depId);
      continue;
    }
    if (asset.sizeBytes !== undefined && asset.sizeBytes <= EMPTY_CODEGEN_MAX_BYTES) {
      emptyCodegenShards.push(depId);
      continue;
    }
    const sha512AssetName = `${assetName}.sha512`;
    toHydrate.push({
      id: depId,
      assetName,
      sha512AssetName,
      hasSha512: assetByName.has(sha512AssetName),
    });
  }

  return {
    targetShardId,
    tuReleaseTag,
    orderedDeps,
    toHydrate,
    missingDeps,
    emptyCodegenShards,
  };
}
