import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  planHydrationClosure,
  type AvailableReleaseAsset,
} from './hydrate-plan.mts';
import {
  formatShardAssetName,
  type AtomicStageConfig,
} from './stage-manifest.mts';

const here = dirname(fileURLToPath(import.meta.url));
const config = JSON.parse(readFileSync(join(here, 'stage-shards.json'), 'utf8')) as AtomicStageConfig;

const GN_SHA8 = 'ABCDEF01';
const MILESTONE = '160.0.8187.0';

function assetFor(id: string, sizeBytes = 1024 * 1024): AvailableReleaseAsset {
  return {
    name: formatShardAssetName(id, GN_SHA8.toLowerCase(), MILESTONE),
    sizeBytes,
  };
}

function sha512For(id: string): AvailableReleaseAsset {
  return {
    name: `${formatShardAssetName(id, GN_SHA8.toLowerCase(), MILESTONE)}.sha512`,
    sizeBytes: 128,
  };
}

test('planHydrationClosure returns topological transitive closure order for content-02', () => {
  const allUpstream = config.shards
    .map((s) => s.id)
    .filter((id) => id !== 'content-02');
  const assets = allUpstream.map((id) => assetFor(id));

  const plan = planHydrationClosure(config, 'content-02', GN_SHA8, MILESTONE, assets);

  assert.equal(plan.targetShardId, 'content-02');
  assert.equal(plan.tuReleaseTag, 'atomic-tu-abcdef01-160.0.8187.0');
  assert.ok(!plan.orderedDeps.includes('content-02'));
  assert.equal(plan.orderedDeps.length, 11);
  assert.deepEqual(plan.missingDeps, []);
  assert.deepEqual(plan.emptyCodegenShards, []);

  const indexOf = (id: string) => plan.orderedDeps.indexOf(id);
  for (const shard of config.shards) {
    if (shard.id === 'content-02') continue;
    for (const dep of shard.dependsOn) {
      assert.ok(
        indexOf(dep) < indexOf(shard.id),
        `expected ${dep} before ${shard.id}`,
      );
    }
  }
});

test('planHydrationClosure skips empty codegen tarballs (<= 64 B) into emptyCodegenShards', () => {
  const assets: AvailableReleaseAsset[] = [
    assetFor('mojo', 500_000),
    assetFor('gpu-ipc', 500_000),
    assetFor('viz', 500_000),
    assetFor('cc', 500_000),
    assetFor('blink-platform', 500_000),
    assetFor('blink-core-01', 22), // core:all_generators empty tarball
    assetFor('blink-core-02', 64), // boundary: <= 64 B treated as empty
    assetFor('blink-core-03', 65), // boundary: > 64 B hydrated
  ];

  const plan = planHydrationClosure(config, 'blink-modules', GN_SHA8, MILESTONE, assets);

  assert.deepEqual(plan.emptyCodegenShards, ['blink-core-01', 'blink-core-02']);
  assert.ok(!plan.toHydrate.some((e) => e.id === 'blink-core-01'));
  assert.ok(!plan.toHydrate.some((e) => e.id === 'blink-core-02'));
  assert.ok(plan.toHydrate.some((e) => e.id === 'blink-core-03'));
  assert.deepEqual(plan.missingDeps, []);
});

test('planHydrationClosure detects missingDeps accurately', () => {
  const assets: AvailableReleaseAsset[] = [
    assetFor('mojo', 1024),
    // gpu-ipc intentionally missing
  ];

  const plan = planHydrationClosure(config, 'viz', GN_SHA8, MILESTONE, assets);

  assert.deepEqual(plan.orderedDeps, ['mojo', 'gpu-ipc']);
  assert.deepEqual(plan.toHydrate.map((e) => e.id), ['mojo']);
  assert.deepEqual(plan.missingDeps, ['gpu-ipc']);
  assert.deepEqual(plan.emptyCodegenShards, []);
});

test('planHydrationClosure matches per-shard .sha512 assets', () => {
  const assets: AvailableReleaseAsset[] = [
    assetFor('mojo'),
    sha512For('mojo'),
    assetFor('gpu-ipc'),
    // no .sha512 for gpu-ipc
  ];

  const plan = planHydrationClosure(config, 'viz', GN_SHA8, MILESTONE, assets);

  assert.deepEqual(plan.toHydrate, [
    {
      id: 'mojo',
      assetName: 'tu-mojo-abcdef01-160.0.8187.0.tar.zst',
      sha512AssetName: 'tu-mojo-abcdef01-160.0.8187.0.tar.zst.sha512',
      hasSha512: true,
    },
    {
      id: 'gpu-ipc',
      assetName: 'tu-gpu-ipc-abcdef01-160.0.8187.0.tar.zst',
      sha512AssetName: 'tu-gpu-ipc-abcdef01-160.0.8187.0.tar.zst.sha512',
      hasSha512: false,
    },
  ]);
});

test('planHydrationClosure throws on unknown targetShardId', () => {
  assert.throws(
    () => planHydrationClosure(config, 'does-not-exist', GN_SHA8, MILESTONE, []),
    /Unknown shard id: "does-not-exist"/,
  );
});
