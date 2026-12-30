/**
 * @file components/content-atomic/deps-parser.mts
 * @description Pure zero-dependency parser for Chromium's `src/DEPS` file.
 * Resolves `vars`, extracts `{ path, repoUrl, sha }` Git dependencies,
 * filters out dead mobile/test/UI bloat, and emits a deterministic
 * `awesome-os/atomic-content-deps/v1` manifest for GitHub Releases caching.
 *
 * Strictly zero npm dependencies, zero `node:*`, `erasableSyntaxOnly: true`.
 */

export type DepsCategory =
  | 'core-engine'
  | 'graphics'
  | 'crypto'
  | 'text-i18n'
  | 'media'
  | 'net-ipc'
  | 'build-host'
  | 'other';

export interface ParsedChromiumDep {
  readonly path: string;
  readonly repoUrl: string;
  readonly sha: string;
  readonly category: DepsCategory;
  readonly assetName: string;
}

export interface AtomicDepsManifest {
  readonly schema: 'awesome-os/atomic-content-deps/v1';
  readonly milestone: string;
  readonly totalParsed: number;
  readonly keptCount: number;
  readonly skippedCount: number;
  readonly deps: readonly ParsedChromiumDep[];
}

const SKIP_PATTERNS: readonly RegExp[] = [
  /android/i,
  /\/ios\//i,
  /^ios\//i,
  /fuchsia/i,
  /chromeos/i,
  /cros/i,
  /web_tests/i,
  /perf_tests/i,
  /catapult/i,
  /devtools/i,
  /deqp/i,
  /VK-GL-CTS/i,
  /pdfium/i,
  /widevine/i,
  /test\/data/i,
  /testdata/i,
  /benchmarks?/i,
  /clusterfuzz/i,
  /third_party\/rust/i,
  /third_party\/r8/i,
  /third_party\/jdk/i,
  /third_party\/gradle/i,
  /third_party\/kotlin/i,
  /third_party\/robolectric/i,
  /third_party\/apache/i,
  /third_party\/espresso/i,
  /third_party\/mockito/i,
  /third_party\/junit/i,
];

function classifyDep(depPath: string): DepsCategory {
  if (/\/(v8|blink|gin)(\/|$)/i.test(depPath)) return 'core-engine';
  if (/\/(skia|dawn|angle|vulkan|swiftshader|libwebp|libjpeg|libpng|wayland|xcb)/i.test(depPath)) return 'graphics';
  if (/\/(boringssl|openssl|nss|fips)/i.test(depPath)) return 'crypto';
  if (/\/(icu|harfbuzz|freetype|fontconfig|libxml|libxslt|re2)/i.test(depPath)) return 'text-i18n';
  if (/\/(webrtc|ffmpeg|opus|libvpx|dav1d|aom|openmax|openh264|libyuv)/i.test(depPath)) return 'media';
  if (/\/(protobuf|abseil|zlib|brotli|zstd|flatbuffers|perfetto|mojo)/i.test(depPath)) return 'net-ipc';
  if (/^(buildtools|tools\/)/i.test(depPath)) return 'build-host';
  return 'other';
}

function shouldSkip(depPath: string, repoUrl?: string): boolean {
  if (repoUrl && /chrome-internal\.googlesource\.com/i.test(repoUrl)) return true;
  return SKIP_PATTERNS.some((re) => re.test(depPath));
}

function makeAssetName(depPath: string, sha: string): string {
  const slug = depPath
    .replace(/^src\//, '')
    .replace(/[^a-zA-Z0-9._-]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 64);
  return `atomic-dep-${slug}-${sha.slice(0, 12)}.tar.zst`;
}

function extractBraceBlock(source: string, key: string): string {
  const re = new RegExp(`^\\s*${key}\\s*=\\s*\\{`, 'm');
  const m = re.exec(source);
  if (!m) return '';
  let depth = 0;
  const start = m.index + m[0].length - 1;
  for (let i = start; i < source.length; i++) {
    const ch = source[i];
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) return source.slice(start + 1, i);
    }
  }
  return source.slice(start + 1);
}

function parseVars(source: string): Map<string, string> {
  const block = extractBraceBlock(source, 'vars');
  const vars = new Map<string, string>();
  const entryRe = /['"]([A-Za-z0-9_.-]+)['"]\s*:\s*['"]([^'"]*)['"]/g;
  let m: RegExpExecArray | null;
  while ((m = entryRe.exec(block)) !== null) {
    vars.set(m[1], m[2]);
  }
  return vars;
}

function evalSimpleExpr(expr: string, vars: ReadonlyMap<string, string>): string | null {
  const cleaned = expr.replace(/#.*$/gm, '').trim().replace(/,+$/, '').trim();
  const parts = cleaned.split('+').map((p) => p.trim()).filter(Boolean);
  if (parts.length === 0) return null;
  let out = '';
  for (const part of parts) {
    const varMatch = /^Var\(\s*['"]([A-Za-z0-9_.-]+)['"]\s*\)$/.exec(part);
    if (varMatch) {
      const val = vars.get(varMatch[1]);
      if (val === undefined) return null;
      out += val;
      continue;
    }
    const strMatch = /^['"]([^'"]*)['"]$/.exec(part);
    if (strMatch) {
      out += strMatch[1];
      continue;
    }
    return null;
  }
  return out;
}

export function parseChromiumDeps(depsText: string, milestone: string): AtomicDepsManifest {
  const vars = parseVars(depsText);
  const depsBlock = extractBraceBlock(depsText, 'deps');
  const seen = new Map<string, ParsedChromiumDep>();
  let totalParsed = 0;
  let skippedCount = 0;

  // Match top-level string values AND dict entries containing `'url': ...`.
  const directRe = /^\s*['"]([^'"]+)['"]\s*:\s*([^\n,{]+(?:\+\s*[^\n,{]+)*)/gm;
  let m: RegExpExecArray | null;
  while ((m = directRe.exec(depsBlock)) !== null) {
    const depPath = m[1].trim();
    if (depPath === 'url') continue;
    const rhs = evalSimpleExpr(m[2], vars);
    if (!rhs || !rhs.includes('@')) continue;
    const at = rhs.lastIndexOf('@');
    const repoUrl = rhs.slice(0, at).trim();
    const sha = rhs.slice(at + 1).trim();
    if (!/^https?:\/\//.test(repoUrl) || !/^[0-9a-f]{7,40}$/i.test(sha)) continue;
    totalParsed++;
    if (shouldSkip(depPath, repoUrl)) {
      skippedCount++;
      continue;
    }
    seen.set(depPath, {
      path: depPath,
      repoUrl,
      sha: sha.toLowerCase(),
      category: classifyDep(depPath),
      assetName: makeAssetName(depPath, sha.toLowerCase()),
    });
  }

  // Also parse dict entries: `'src/foo': { 'url': Var(...) + '/foo.git@' + '...' }`
  const dictRe = /['"]([^'"]+)['"]\s*:\s*\{[^{}]*['"]url['"]\s*:\s*([^,\n}]+(?:\+\s*[^,\n}]+)*)/g;
  while ((m = dictRe.exec(depsBlock)) !== null) {
    const depPath = m[1].trim();
    if (seen.has(depPath)) continue;
    const rhs = evalSimpleExpr(m[2], vars);
    if (!rhs || !rhs.includes('@')) continue;
    const at = rhs.lastIndexOf('@');
    const repoUrl = rhs.slice(0, at).trim();
    const sha = rhs.slice(at + 1).trim();
    if (!/^https?:\/\//.test(repoUrl) || !/^[0-9a-f]{7,40}$/i.test(sha)) continue;
    totalParsed++;
    if (shouldSkip(depPath, repoUrl)) {
      skippedCount++;
      continue;
    }
    seen.set(depPath, {
      path: depPath,
      repoUrl,
      sha: sha.toLowerCase(),
      category: classifyDep(depPath),
      assetName: makeAssetName(depPath, sha.toLowerCase()),
    });
  }

  const deps = [...seen.values()].sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  return {
    schema: 'awesome-os/atomic-content-deps/v1',
    milestone,
    totalParsed,
    keptCount: deps.length,
    skippedCount,
    deps,
  };
}
