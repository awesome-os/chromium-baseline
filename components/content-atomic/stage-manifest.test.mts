import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  formatShardAssetName,
  planResumableShards,
  validateStageConfig,
  type AtomicStageConfig,
} from './stage-manifest.mts';

const here = dirname(fileURLToPath(import.meta.url));
const config = JSON.parse(readFileSync(join(here, 'stage-shards.json'), 'utf8')) as AtomicStageConfig;

test('stage-shards.json is a valid acyclic 12-shard DAG within GitHub 2 GiB release limit', () => {
  validateStageConfig(config);
  assert.equal(config.shards.length, 12);
  assert.ok(config.maxAssetBytes < 2_000_000_000);
});

test('planResumableShards skips cached shards and isolates single-shard retry', () => {
  const gnSha = 'abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789';
  const cachedMojo = formatShardAssetName('mojo', 'abcdef01', '160.0.8187.0');
  const full = planResumableShards(config, {
    milestone: '160.0.8187.0',
    gnSha256: gnSha,
    existingAssets: [cachedMojo],
  });

  assert.equal(full.srcReleaseTag, 'atomic-src-160.0.8187.0');
  assert.equal(full.tuReleaseTag, 'atomic-tu-abcdef01-160.0.8187.0');
  assert.deepEqual(full.skippedCached, ['mojo']);
  assert.equal(full.toBuild.length, 11);
  assert.ok(full.waves.length >= 6);

  const retry = planResumableShards(config, {
    milestone: '160.0.8187.0',
    gnSha256: gnSha,
    onlyShard: 'blink-core-03',
  });
  assert.deepEqual(retry.toBuild, ['blink-core-03']);
  assert.equal(retry.waves.length, 1);
});

test('validateStageConfig rejects cycles and dangling dependencies', () => {
  assert.throws(() => validateStageConfig({
    ...config,
    shards: [
      { id: 'a', stage: 2, ninjaTarget: '//a', dependsOn: ['b'], timeoutMinutes: 10 },
      { id: 'b', stage: 2, ninjaTarget: '//b', dependsOn: ['a'], timeoutMinutes: 10 },
    ],
  }), /Cycle detected/);

  assert.throws(() => validateStageConfig({
    ...config,
    shards: [
      { id: 'a', stage: 2, ninjaTarget: '//a', dependsOn: ['missing'], timeoutMinutes: 10 },
    ],
  }), /dangling dependency/);
});
