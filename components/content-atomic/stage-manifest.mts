/**
 * @file components/content-atomic/stage-manifest.mts
 * @description Pure zero-dependency DAG validator & resumable shard planner
 * for building the atomic Chromium content layer on GitHub Releases storage
 * (no R2/S3/LAN required).
 *
 * Strictly `erasableSyntaxOnly: true`, zero npm dependencies, zero `node:*`.
 */

export interface AtomicStageShard {
  readonly id: string;
  readonly stage: number;
  readonly ninjaTarget: string;
  readonly dependsOn: readonly string[];
  readonly timeoutMinutes: number;
}

export interface AtomicSigningContract {
  readonly scheme: 'ed25519-sha512-v1';
  readonly keyEnv: string;
  readonly allowDevFallback: false;
}

export interface AtomicStageConfig {
  readonly schemaVersion: 1;
  readonly kind: 'awesome-os/atomic-content-stage-shards';
  readonly storage: 'github-releases';
  readonly treeManifestSchema?: 'awesome-os.v11-tree.v1';
  readonly maxAssetBytes: number;
  readonly warmCasMaxAssetBytes?: number;
  readonly chunkSizeFlag: string;
  readonly signing?: AtomicSigningContract;
  readonly srcReleaseTagTemplate: string;
  readonly tuReleaseTagTemplate: string;
  readonly finalReleaseTagTemplate: string;
  readonly shards: readonly AtomicStageShard[];
}

export interface V11TreeHeader {
  readonly schema: 'awesome-os.v11-tree.v1';
  readonly abiMagic: '0x33564742';
  readonly casLayout: 'v11';
  readonly tuReleaseTag: string;
  readonly warmCasMaxAssetBytes: number;
  readonly signingScheme: 'ed25519-sha512-v1';
  readonly allowDevFallback: false;
  readonly assetCount: number;
  readonly shardAssets: readonly string[];
}

export interface PlannedShard {
  readonly id: string;
  readonly assetName: string;
  readonly ninjaTarget: string;
  readonly dependsOn: readonly string[];
  readonly timeoutMinutes: number;
  readonly wave: number;
  readonly action: 'skip-cached' | 'build';
}

export interface AtomicStagePlan {
  readonly srcReleaseTag: string;
  readonly tuReleaseTag: string;
  readonly waves: readonly (readonly PlannedShard[])[];
  readonly toBuild: readonly string[];
  readonly skippedCached: readonly string[];
}

const GITHUB_RELEASE_SAFE_MAX_BYTES = 2_000_000_000;

export function validateStageConfig(config: AtomicStageConfig): void {
  if (config.schemaVersion !== 1 || config.kind !== 'awesome-os/atomic-content-stage-shards') {
    throw new Error('Invalid stage-shards.json schemaVersion or kind');
  }
  if (config.storage !== 'github-releases') {
    throw new Error(`Expected storage "github-releases", got "${String(config.storage)}"`);
  }
  if (!Number.isFinite(config.maxAssetBytes) || config.maxAssetBytes <= 0 || config.maxAssetBytes > GITHUB_RELEASE_SAFE_MAX_BYTES) {
    throw new Error(`maxAssetBytes must be in (0, ${GITHUB_RELEASE_SAFE_MAX_BYTES}], got ${config.maxAssetBytes}`);
  }
  if (config.warmCasMaxAssetBytes !== undefined) {
    if (!Number.isFinite(config.warmCasMaxAssetBytes) || config.warmCasMaxAssetBytes <= 0 || config.warmCasMaxAssetBytes > config.maxAssetBytes) {
      throw new Error(`warmCasMaxAssetBytes must be in (0, ${config.maxAssetBytes}], got ${config.warmCasMaxAssetBytes}`);
    }
  }
  if (config.signing !== undefined) {
    if (config.signing.scheme !== 'ed25519-sha512-v1') {
      throw new Error(`Unsupported signing scheme: "${String(config.signing.scheme)}"`);
    }
    if ((config.signing.allowDevFallback as boolean) !== false) {
      throw new Error('signing.allowDevFallback must be false (hardcoded dev seed fallback forbidden)');
    }
    if (!config.signing.keyEnv || !config.signing.keyEnv.trim()) {
      throw new Error('signing.keyEnv must be non-empty');
    }
  }
  if (!Array.isArray(config.shards) || config.shards.length === 0) {
    throw new Error('stage-shards.json must define at least one shard');
  }

  const ids = new Set<string>();
  for (const shard of config.shards) {
    if (!shard.id || ids.has(shard.id)) {
      throw new Error(`Duplicate or empty shard id: "${shard.id}"`);
    }
    ids.add(shard.id);
    if (!Number.isFinite(shard.timeoutMinutes) || shard.timeoutMinutes <= 0 || shard.timeoutMinutes > 350) {
      throw new Error(`Shard "${shard.id}" timeoutMinutes must be in (0, 350] matching workflow job cap`);
    }
  }
  for (const shard of config.shards) {
    for (const dep of shard.dependsOn) {
      if (!ids.has(dep)) {
        throw new Error(`Shard "${shard.id}" has dangling dependency "${dep}"`);
      }
    }
  }

  // Cycle check via Kahn topological sweep.
  const indeg = new Map<string, number>();
  const children = new Map<string, string[]>();
  for (const shard of config.shards) {
    indeg.set(shard.id, shard.dependsOn.length);
    for (const dep of shard.dependsOn) {
      const list = children.get(dep) ?? [];
      list.push(shard.id);
      children.set(dep, list);
    }
  }
  const queue = [...indeg.entries()].filter(([, d]) => d === 0).map(([id]) => id);
  let visited = 0;
  while (queue.length > 0) {
    const cur = queue.shift()!;
    visited++;
    for (const next of children.get(cur) ?? []) {
      const d = (indeg.get(next) ?? 0) - 1;
      indeg.set(next, d);
      if (d === 0) queue.push(next);
    }
  }
  if (visited !== config.shards.length) {
    throw new Error('Cycle detected in stage-shards.json dependency graph');
  }
}

export function formatShardAssetName(shardId: string, gnSha8: string, milestone: string): string {
  const safeMilestone = milestone.replace(/[^a-zA-Z0-9._-]/g, '_');
  return `tu-${shardId}-${gnSha8}-${safeMilestone}.tar.zst`;
}

export function planResumableShards(
  config: AtomicStageConfig,
  opts: {
    readonly milestone: string;
    readonly gnSha256: string;
    readonly existingAssets?: readonly string[];
    readonly onlyShard?: string | null;
  },
): AtomicStagePlan {
  validateStageConfig(config);
  const gnSha8 = opts.gnSha256.slice(0, 8).toLowerCase();
  const safeMilestone = opts.milestone.replace(/[^a-zA-Z0-9._-]/g, '_');
  const existing = new Set(opts.existingAssets ?? []);

  const srcReleaseTag = config.srcReleaseTagTemplate.replaceAll('{milestone}', safeMilestone);
  const tuReleaseTag = config.tuReleaseTagTemplate
    .replaceAll('{gnSha8}', gnSha8)
    .replaceAll('{milestone}', safeMilestone);

  const byId = new Map(config.shards.map((s) => [s.id, s]));
  const waveOf = new Map<string, number>();

  function computeWave(id: string): number {
    const cached = waveOf.get(id);
    if (cached !== undefined) return cached;
    const shard = byId.get(id)!;
    const w = shard.dependsOn.length === 0
      ? 0
      : 1 + Math.max(...shard.dependsOn.map((d) => computeWave(d)));
    waveOf.set(id, w);
    return w;
  }

  const selected = opts.onlyShard
    ? config.shards.filter((s) => s.id === opts.onlyShard)
    : config.shards;
  if (opts.onlyShard && selected.length === 0) {
    throw new Error(`Unknown shard id: "${opts.onlyShard}"`);
  }

  const maxWave = Math.max(...selected.map((s) => computeWave(s.id)));
  const waves: PlannedShard[][] = Array.from({ length: maxWave + 1 }, () => []);
  const toBuild: string[] = [];
  const skippedCached: string[] = [];

  for (const shard of selected) {
    const wave = computeWave(shard.id);
    const assetName = formatShardAssetName(shard.id, gnSha8, safeMilestone);
    const action = existing.has(assetName) ? 'skip-cached' : 'build';
    if (action === 'build') toBuild.push(shard.id);
    else skippedCached.push(shard.id);

    waves[wave].push({
      id: shard.id,
      assetName,
      ninjaTarget: shard.ninjaTarget,
      dependsOn: shard.dependsOn,
      timeoutMinutes: shard.timeoutMinutes,
      wave,
      action,
    });
  }

  return {
    srcReleaseTag,
    tuReleaseTag,
    waves: waves.filter((w) => w.length > 0),
    toBuild,
    skippedCached,
  };
}

/**
 * Fail-closed Ed25519 signing seed resolver. Never falls back to a public
 * hardcoded dev seed (unlike legacy warm-global-cas dev helpers).
 */
export function resolveSigningSeedHex(envValue: string | undefined): string | null {
  if (!envValue) return null;
  const trimmed = envValue.trim().toLowerCase();
  return /^[0-9a-f]{64}$/.test(trimmed) ? trimmed : null;
}

/**
 * Emits a `holo-v11` compatible `awesome-os.v11-tree.v1` header for an atomic
 * content stage plan so `warm-global-cas.mts` can index shard assets cleanly.
 */
export function buildV11TreeHeader(
  config: AtomicStageConfig,
  plan: AtomicStagePlan,
): V11TreeHeader {
  validateStageConfig(config);
  const shardAssets = plan.waves
    .flatMap((w) => w.map((s) => s.assetName))
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  return {
    schema: 'awesome-os.v11-tree.v1',
    abiMagic: '0x33564742',
    casLayout: 'v11',
    tuReleaseTag: plan.tuReleaseTag,
    warmCasMaxAssetBytes: config.warmCasMaxAssetBytes ?? 262_144_000,
    signingScheme: 'ed25519-sha512-v1',
    allowDevFallback: false,
    assetCount: shardAssets.length,
    shardAssets,
  };
}
