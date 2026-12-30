import assert from 'node:assert/strict';
import test from 'node:test';
import { parseChromiumDeps } from './deps-parser.mts';

const SAMPLE_DEPS = `
vars = {
  'chromium_git': 'https://chromium.googlesource.com',
  'boringssl_git': 'https://boringssl.googlesource.com',
  'v8_rev': '7427a22c9380da167dab7e1a1e46add403e7ed47',
  'boringssl_rev': '289645a450721a7210bf9c69d42bf40a0f1ee730',
}

deps = {
  'src/v8': Var('chromium_git') + '/v8/v8.git@' + Var('v8_rev'),
  'src/third_party/boringssl/src': {
    'url': Var('boringssl_git') + '/boringssl.git@' + Var('boringssl_rev'),
    'condition': 'not build_with_chromium',
  },
  'src/third_party/skia': 'https://skia.googlesource.com/skia.git@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  'src/third_party/catapult': 'https://chromium.googlesource.com/catapult.git@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  'src/third_party/android_deps': 'https://chromium.googlesource.com/android_deps.git@cccccccccccccccccccccccccccccccccccccccc',
  'src/components/internal': 'https://chrome-internal.googlesource.com/private/internal.git@dddddddddddddddddddddddddddddddddddddddd',
}
`;

test('parseChromiumDeps resolves vars, dict url entries, and filters dead bloat', () => {
  const manifest = parseChromiumDeps(SAMPLE_DEPS, '160.0.8187.0');
  assert.equal(manifest.schema, 'awesome-os/atomic-content-deps/v1');
  assert.equal(manifest.totalParsed, 6);
  assert.equal(manifest.keptCount, 3);
  assert.equal(manifest.skippedCount, 3);

  const byPath = new Map(manifest.deps.map((d) => [d.path, d]));
  assert.equal(byPath.get('src/v8')?.repoUrl, 'https://chromium.googlesource.com/v8/v8.git');
  assert.equal(byPath.get('src/v8')?.category, 'core-engine');
  assert.equal(byPath.get('src/third_party/boringssl/src')?.category, 'crypto');
  assert.equal(byPath.get('src/third_party/skia')?.category, 'graphics');
  assert.equal(byPath.has('src/third_party/catapult'), false);
  assert.equal(byPath.has('src/third_party/android_deps'), false);
});
