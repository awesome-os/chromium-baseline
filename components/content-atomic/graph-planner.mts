// Single-pass, non-AST Ninja graph planner and preflight auditor.
//
// Reads the Ninja files GN generated (build.ninja + every `subninja`), without compiling
// anything and without parsing C/C++ sources, and produces:
//   1. a preflight audit: missing input files, missing `-l<name>` libraries, missing host tools
//   2. a component DAG of shared libraries (`solink` edges) partitioned into topological waves
//   3. a zero-overlap assignment of every object file to exactly one (wave, bucket)
//
// Node 24+ native TypeScript (type stripping). Keep this file erasable-syntax only.

import { createHash } from "node:crypto";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { delimiter, dirname, join, posix, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export interface PlanOptions {
  outDir: string;
  srcDir: string;
  rootTarget: string;
  milestone?: string;
  maxObjectsPerBucket?: number;
  libDirs?: string[];
  tools?: string[];
  pathDirs?: string[];
  b8gReplacementsPath?: string;
  closureRoots?: string[];
}

export interface MissingInputGroup {
  group: string;
  count: number;
  samples: string[];
  b8gReplacement?: string;
}

export interface ComponentPlan {
  so: string;
  wave: number;
  triplet: string;
  upstream: string[];
  objects: number;
  tocInputs: string[];
}

export interface BucketPlan {
  id: string;
  wave: number;
  components: string[];
  objectCount: number;
  objects: string[];
}

export interface WavePlan {
  wave: number;
  components: number;
  objects: number;
  buckets: number;
}

export interface GraphPlan {
  schema: string;
  rootTarget: string;
  milestone: string;
  edges: number;
  ninjaFiles: number;
  components: ComponentPlan[];
  waves: WavePlan[];
  buckets: BucketPlan[];
  stats: {
    objects: number;
    unownedObjects: number;
    sharedObjects: number;
    overlapCount: number;
    cycleCount: number;
    unknownSoDeps: number;
    closureEdges?: number;
    closureObjects?: number;
    closureComponents?: number;
    closureMissingInputs?: number;
  };
  audit: {
    missingInputs: { count: number; groups: MissingInputGroup[] };
    missingLibs: string[];
    missingTools: string[];
  };
}

interface Edge {
  outputs: string[];
  rule: string;
  inputs: string[];
  implicit: string[];
  orderOnly: string[];
  vars: Record<string, string>;
}

const DEFAULT_LIB_DIRS = ["/usr/lib/x86_64-linux-gnu", "/usr/lib", "/lib/x86_64-linux-gnu", "/lib", "/usr/lib64", "/tmp/aos-core/lib"];
const DEFAULT_TOOLS = ["gperf", "nasm", "go", "node", "python3", "zstd", "ld.lld"];

function protect(s: string): string {
  return s.replace(/\$\$/g, "\u0001").replace(/\$ /g, "\u0002").replace(/\$:/g, "\u0003");
}

function restore(s: string): string {
  return s.replace(/\u0001/g, "$").replace(/\u0002/g, " ").replace(/\u0003/g, ":");
}

function norm(p: string): string {
  return posix.normalize(restore(p).split("\\").join("/"));
}

function tokens(s: string): string[] {
  return s.split(/ +/).filter((t) => t.length > 0);
}

function parseBuildLine(line: string): Omit<Edge, "vars"> | null {
  const text = protect(line.slice("build ".length));
  const colon = text.indexOf(": ");
  if (colon < 0) return null;
  const left = tokens(text.slice(0, colon));
  const right = tokens(text.slice(colon + 2));
  if (right.length === 0) return null;
  const outputs: string[] = [];
  let mode = 0;
  for (const t of left) {
    if (t === "|" || t === "||") {
      mode = 1;
      continue;
    }
    if (mode === 0 || mode === 1) outputs.push(norm(t));
  }
  const rule = restore(right[0]);
  const inputs: string[] = [];
  const implicit: string[] = [];
  const orderOnly: string[] = [];
  let section = 0;
  for (const t of right.slice(1)) {
    if (t === "|") {
      section = 1;
      continue;
    }
    if (t === "||") {
      section = 2;
      continue;
    }
    const p = norm(t);
    if (section === 0) inputs.push(p);
    else if (section === 1) implicit.push(p);
    else orderOnly.push(p);
  }
  return { outputs, rule, inputs, implicit, orderOnly };
}

function parseNinjaTree(outDir: string): { edges: Edge[]; files: number } {
  const edges: Edge[] = [];
  const seen = new Set<string>();
  const queue: string[] = [resolve(outDir, "build.ninja")];
  let files = 0;
  while (queue.length > 0) {
    const file = queue.shift() as string;
    if (seen.has(file)) continue;
    seen.add(file);
    if (!existsSync(file)) continue;
    files++;
    const lines = readFileSync(file, "utf8").replace(/\$\r?\n[ \t]*/g, "").split(/\r?\n/);
    let current: Edge | null = null;
    for (const raw of lines) {
      if (raw.startsWith("build ")) {
        const e = parseBuildLine(raw);
        current = e ? { ...e, vars: {} } : null;
        if (current) edges.push(current);
        continue;
      }
      if (/^[ \t]+\S/.test(raw)) {
        if (current) {
          const m = /^[ \t]+([A-Za-z0-9_.-]+)[ \t]*=[ \t]*(.*)$/.exec(raw);
          if (m) current.vars[m[1]] = restore(protect(m[2]));
        }
        continue;
      }
      current = null;
      const sub = /^(?:subninja|include)[ \t]+(\S+)/.exec(raw);
      if (sub) queue.push(resolve(outDir, restore(protect(sub[1]))));
    }
  }
  return { edges, files };
}

function findTool(name: string, dirs: string[]): boolean {
  const exts = process.platform === "win32" ? ["", ".exe", ".cmd", ".bat"] : [""];
  for (const d of dirs) {
    for (const e of exts) {
      if (existsSync(join(d, name + e))) return true;
    }
  }
  return false;
}

function groupOf(p: string): string {
  const parts = p.replace(/^(\.\.\/)+/, "").split("/");
  if (parts[0] === "third_party" && parts.length > 1) return `${parts[0]}/${parts[1]}`;
  return parts[0] ?? "";
}

function sha256(s: string): string {
  return createHash("sha256").update(s).digest("hex");
}

interface B8gReplacement {
  upstream: string;
  b8g: string;
}

function loadB8gReplacements(path: string): B8gReplacement[] {
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as { replacements?: unknown };
    if (!Array.isArray(parsed.replacements)) return [];
    const out: B8gReplacement[] = [];
    for (const r of parsed.replacements as Array<Record<string, unknown>>) {
      if (typeof r["upstream"] === "string" && typeof r["b8g"] === "string") {
        out.push({ upstream: r["upstream"], b8g: r["b8g"] });
      }
    }
    return out;
  } catch {
    return [];
  }
}

function stripUp(p: string): string {
  return p.replace(/^(\.\.\/)+/, "");
}

function matchOutput(output: string, pattern: string): boolean {
  const clean = norm(pattern.replace(/^\/\//, ""));
  if (!clean) return false;
  if (output === clean || posix.basename(output) === clean) return true;
  if (output.startsWith(clean + "/") || output.startsWith(clean + ".")) return true;
  if (output.startsWith("obj/" + clean + "/") || output.startsWith("obj/" + clean + ".")) return true;
  return false;
}

function findClosureRootEdges(edges: Edge[], rootTarget: string, closureRoots?: string[]): Edge[] {
  const matched = new Set<Edge>();
  if (closureRoots && closureRoots.length > 0) {
    for (const e of edges) {
      if (e.outputs.some((o) => closureRoots.some((r) => matchOutput(o, r)))) {
        matched.add(e);
      }
    }
    return [...matched];
  }

  const stripped = rootTarget.replace(/^\/\//, "").split(":")[0] ?? "";
  if (!stripped) return [];
  for (const e of edges) {
    if (e.outputs.some((o) => matchOutput(o, stripped))) {
      matched.add(e);
    }
  }
  if (matched.size > 0) return [...matched];

  const topPkg = stripped.split("/")[0];
  if (topPkg) {
    const soName = `lib${topPkg}.so`;
    for (const e of edges) {
      if (e.rule.includes("solink") && e.outputs.some((o) => o === soName || posix.basename(o) === soName)) {
        matched.add(e);
      }
    }
  }
  return [...matched];
}

function computeClosure(
  edges: Edge[],
  producedBy: Map<string, Edge>,
  missingSet: Set<string>,
  rootTarget: string,
  closureRoots?: string[],
): {
  closureEdges: number;
  closureObjects: number;
  closureComponents: number;
  closureMissingInputs: number;
} | null {
  const rootEdges = findClosureRootEdges(edges, rootTarget, closureRoots);
  if (rootEdges.length === 0) return null;

  const visitedEdges = new Set<Edge>(rootEdges);
  const visitedPaths = new Set<string>();
  const queue: Edge[] = [...rootEdges];
  while (queue.length > 0) {
    const e = queue.pop() as Edge;
    const solibs = e.vars["solibs"] ? tokens(e.vars["solibs"]).map(norm) : [];
    for (const p of [...e.inputs, ...e.implicit, ...e.orderOnly, ...solibs]) {
      if (visitedPaths.has(p)) continue;
      visitedPaths.add(p);
      const producer = producedBy.get(p);
      if (producer && !visitedEdges.has(producer)) {
        visitedEdges.add(producer);
        queue.push(producer);
      }
    }
  }

  const closureObjs = new Set<string>();
  const closureComps = new Set<string>();
  const closureMissing = new Set<string>();
  for (const e of visitedEdges) {
    for (const o of e.outputs) {
      if (o.endsWith(".o")) closureObjs.add(o);
      if (e.rule.includes("solink") && o.endsWith(".so")) closureComps.add(o);
    }
    for (const p of [...e.inputs, ...e.implicit]) {
      if (missingSet.has(p)) closureMissing.add(p);
    }
  }

  return {
    closureEdges: visitedEdges.size,
    closureObjects: closureObjs.size,
    closureComponents: closureComps.size,
    closureMissingInputs: closureMissing.size,
  };
}

function tagReplacement(g: MissingInputGroup, reps: B8gReplacement[]): string | undefined {
  // Longest upstream prefix wins.
  const sorted = [...reps].sort((a, b) => b.upstream.length - a.upstream.length);
  for (const r of sorted) {
    const up = r.upstream;
    if (g.group === up) return r.b8g;
    if (up.startsWith(g.group + "/") && g.samples.some((s) => stripUp(s).startsWith(up + "/"))) return r.b8g;
    if (g.group.startsWith(up + "/")) return r.b8g;
  }
  return undefined;
}

export function planNinjaGraph(opts: PlanOptions): GraphPlan {
  const milestone = opts.milestone ?? "0.0.0";
  const maxPerBucket = opts.maxObjectsPerBucket ?? 2000;
  const outDir = resolve(opts.outDir);
  const { edges, files } = parseNinjaTree(outDir);

  const producedBy = new Map<string, Edge>();
  for (const e of edges) for (const o of e.outputs) producedBy.set(o, e);

  // --- preflight audit ---
  const checked = new Set<string>();
  const missing: string[] = [];
  for (const e of edges) {
    for (const p of [...e.inputs, ...e.implicit]) {
      if (checked.has(p)) continue;
      checked.add(p);
      if (producedBy.has(p) || p.includes("$")) continue;
      if (!existsSync(resolve(outDir, p))) missing.push(p);
    }
  }
  const byGroup = new Map<string, string[]>();
  for (const p of missing.sort()) {
    const g = groupOf(p);
    const arr = byGroup.get(g) ?? [];
    arr.push(p);
    byGroup.set(g, arr);
  }
  const groups: MissingInputGroup[] = [...byGroup.entries()]
    .map(([group, arr]) => ({ group, count: arr.length, samples: arr.slice(0, 5) }))
    .sort((a, b) => b.count - a.count || a.group.localeCompare(b.group))
    .slice(0, 50);

  const b8gReps = loadB8gReplacements(
    opts.b8gReplacementsPath ?? join(dirname(fileURLToPath(import.meta.url)), "b8g-replacements.json"),
  );
  for (const g of groups) {
    const tag = tagReplacement(g, b8gReps);
    if (tag) g.b8gReplacement = tag;
  }

  const libNames = new Set<string>();
  for (const e of edges) {
    const libs = e.vars["libs"];
    if (!libs) continue;
    for (const t of tokens(libs)) if (t.startsWith("-l") && t.length > 2) libNames.add(t.slice(2));
  }
  const libDirs = opts.libDirs ?? DEFAULT_LIB_DIRS;
  const listing = new Map<string, string[]>();
  for (const d of libDirs) {
    try {
      listing.set(d, readdirSync(d));
    } catch {
      listing.set(d, []);
    }
  }
  const missingLibs: string[] = [];
  for (const name of [...libNames].sort()) {
    const so = `lib${name}.so`;
    const a = `lib${name}.a`;
    let found = false;
    for (const names of listing.values()) {
      if (names.some((n) => n === a || n === so || n.startsWith(so + "."))) {
        found = true;
        break;
      }
    }
    if (!found) missingLibs.push(name);
  }

  const pathDirs = opts.pathDirs ?? (process.env["PATH"] ?? "").split(delimiter).filter((d) => d.length > 0);
  const srcToolDirs = [join(resolve(opts.srcDir), "third_party", "llvm-build", "Release+Asserts", "bin")];
  const missingTools: string[] = [];
  for (const t of opts.tools ?? DEFAULT_TOOLS) {
    if (!findTool(t, [...pathDirs, ...srcToolDirs])) missingTools.push(t);
  }

  // --- component DAG ---
  const soEdges = new Map<string, Edge>();
  for (const e of edges) {
    if (!e.rule.includes("solink")) continue;
    const so = e.outputs.find((o) => o.endsWith(".so"));
    if (so) soEdges.set(so, e);
  }
  const soNames = [...soEdges.keys()].sort();

  const staticCache = new Map<string, string[]>();
  function objectsOf(input: string, visiting: Set<string>): string[] {
    if (input.endsWith(".o")) return [input];
    if (!input.endsWith(".a")) return [];
    const cached = staticCache.get(input);
    if (cached) return cached;
    if (visiting.has(input)) return [];
    visiting.add(input);
    const e = producedBy.get(input);
    const out: string[] = [];
    if (e) for (const i of e.inputs) out.push(...objectsOf(i, visiting));
    visiting.delete(input);
    staticCache.set(input, out);
    return out;
  }

  const claims = new Map<string, Set<string>>();
  const upstream = new Map<string, Set<string>>();
  const tocInputs = new Map<string, string[]>();
  let unknownSoDeps = 0;
  for (const so of soNames) {
    const e = soEdges.get(so) as Edge;
    const owned = new Set<string>();
    for (const i of e.inputs) for (const o of objectsOf(i, new Set())) owned.add(o);
    claims.set(so, owned);
    const ups = new Set<string>();
    const tocs: string[] = [];
    const depTokens = [...tokens(e.vars["solibs"] ?? "").map(norm), ...e.inputs, ...e.implicit];
    for (const t of depTokens) {
      let dep = "";
      if (t.endsWith(".so.TOC")) {
        dep = t.slice(0, -4);
        tocs.push(t);
      } else if (t.endsWith(".so")) dep = t;
      if (!dep || dep === so) continue;
      if (soEdges.has(dep)) ups.add(dep);
      else unknownSoDeps++;
    }
    upstream.set(so, ups);
    tocInputs.set(so, [...new Set(tocs)].sort());
  }

  const wave = new Map<string, number>();
  const remaining = new Set(soNames);
  let current = 0;
  while (remaining.size > 0) {
    const ready: string[] = [];
    for (const so of remaining) {
      const ups = upstream.get(so) as Set<string>;
      let ok = true;
      for (const u of ups) if (remaining.has(u)) ok = false;
      if (ok) ready.push(so);
    }
    if (ready.length === 0) break;
    for (const so of ready) {
      wave.set(so, current);
      remaining.delete(so);
    }
    current++;
  }
  const cycleCount = remaining.size;
  for (const so of [...remaining].sort()) wave.set(so, current);
  const maxWave = soNames.length === 0 ? -1 : Math.max(...soNames.map((s) => wave.get(s) as number));

  // --- zero-overlap object ownership (lowest wave wins, then path order) ---
  const claimants = new Map<string, string[]>();
  for (const so of soNames) {
    for (const o of claims.get(so) as Set<string>) {
      const arr = claimants.get(o) ?? [];
      arr.push(so);
      claimants.set(o, arr);
    }
  }
  const ownedBy = new Map<string, string[]>();
  let sharedObjects = 0;
  for (const [o, arr] of claimants) {
    if (arr.length > 1) sharedObjects++;
    arr.sort((a, b) => (wave.get(a) as number) - (wave.get(b) as number) || a.localeCompare(b));
    const owner = arr[0];
    const list = ownedBy.get(owner) ?? [];
    list.push(o);
    ownedBy.set(owner, list);
  }
  for (const list of ownedBy.values()) list.sort();

  const buckets: BucketPlan[] = [];
  for (let w = 0; w <= maxWave; w++) {
    const inWave = soNames.filter((s) => wave.get(s) === w);
    let n = 0;
    let bucket: BucketPlan | null = null;
    for (const so of inWave) {
      for (const o of ownedBy.get(so) ?? []) {
        if (!bucket || bucket.objectCount >= maxPerBucket) {
          bucket = { id: `w${w}-b${n++}`, wave: w, components: [], objectCount: 0, objects: [] };
          buckets.push(bucket);
        }
        if (!bucket.components.includes(so)) bucket.components.push(so);
        bucket.objects.push(o);
        bucket.objectCount++;
      }
    }
  }

  const seenObjects = new Set<string>();
  let overlapCount = 0;
  for (const b of buckets) {
    for (const o of b.objects) {
      if (seenObjects.has(o)) overlapCount++;
      seenObjects.add(o);
    }
  }

  const components: ComponentPlan[] = soNames.map((so) => {
    const owned = ownedBy.get(so) ?? [];
    return {
      so,
      wave: wave.get(so) as number,
      triplet: `${milestone}-${sha256(so + "\n" + owned.join("\n")).slice(0, 8)}`,
      upstream: [...(upstream.get(so) as Set<string>)].sort(),
      objects: owned.length,
      tocInputs: tocInputs.get(so) ?? [],
    };
  });
  const waves: WavePlan[] = [];
  for (let w = 0; w <= maxWave; w++) {
    const comps = components.filter((c) => c.wave === w);
    waves.push({
      wave: w,
      components: comps.length,
      objects: comps.reduce((n, c) => n + c.objects, 0),
      buckets: buckets.filter((b) => b.wave === w).length,
    });
  }

  const allObjects = new Set<string>();
  for (const e of edges) for (const o of e.outputs) if (o.endsWith(".o")) allObjects.add(o);

  const closure = computeClosure(edges, producedBy, new Set(missing), opts.rootTarget, opts.closureRoots);

  return {
    schema: "awesome-os/atomic-build-plan/v1",
    rootTarget: opts.rootTarget,
    milestone,
    edges: edges.length,
    ninjaFiles: files,
    components,
    waves,
    buckets,
    stats: {
      objects: seenObjects.size,
      unownedObjects: Math.max(0, allObjects.size - seenObjects.size),
      sharedObjects,
      overlapCount,
      cycleCount,
      unknownSoDeps,
      ...(closure ?? {}),
    },
    audit: {
      missingInputs: { count: missing.length, groups },
      missingLibs,
      missingTools,
    },
  };
}

function summarize(plan: GraphPlan): string {
  const lines: string[] = [];
  lines.push(
    `GRAPH_PLAN_OK waves=${plan.waves.length} components=${plan.components.length} objects=${plan.stats.objects} ` +
      `buckets=${plan.buckets.length} overlap=${plan.stats.overlapCount} ` +
      `missingInputs=${plan.audit.missingInputs.count} missingLibs=${plan.audit.missingLibs.length} ` +
      `missingTools=${plan.audit.missingTools.length}`,
  );
  lines.push(
    `edges=${plan.edges} ninjaFiles=${plan.ninjaFiles} unowned=${plan.stats.unownedObjects} ` +
      `shared=${plan.stats.sharedObjects} cycles=${plan.stats.cycleCount}`,
  );
  if (plan.stats.closureEdges !== undefined) {
    lines.push(
      `closure: edges=${plan.stats.closureEdges} components=${plan.stats.closureComponents ?? 0} ` +
        `objects=${plan.stats.closureObjects ?? 0} missingInputs=${plan.stats.closureMissingInputs ?? 0}`,
    );
  }
  lines.push("wave  components  objects  buckets");
  for (const w of plan.waves) {
    lines.push(`${String(w.wave).padStart(4)}  ${String(w.components).padStart(10)}  ${String(w.objects).padStart(7)}  ${String(w.buckets).padStart(7)}`);
  }
  if (plan.audit.missingInputs.count > 0) {
    lines.push("MISSING_INPUT_GROUPS (top 20):");
    for (const g of plan.audit.missingInputs.groups.slice(0, 20)) {
      const tag = g.b8gReplacement ? ` [-> ${g.b8gReplacement}]` : "";
      lines.push(`  ${g.group} x${g.count}${tag}  e.g. ${g.samples[0]}`);
    }
  }
  if (plan.audit.missingLibs.length > 0) lines.push(`MISSING_LIBS: ${plan.audit.missingLibs.join(" ")}`);
  if (plan.audit.missingTools.length > 0) lines.push(`MISSING_TOOLS: ${plan.audit.missingTools.join(" ")}`);
  return lines.join("\n");
}

const isMain = process.argv[1] !== undefined && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const [outDir, srcDir, rootTarget, outputJson, milestone] = process.argv.slice(2);
  if (!outDir || !srcDir || !rootTarget || !outputJson) {
    console.error("usage: graph-planner.mts <outDir> <srcDir> <rootTarget> <outputJsonPath> [milestone]");
    process.exit(2);
  }
  if (!existsSync(join(outDir, "build.ninja"))) {
    console.error(`graph-planner: ${join(outDir, "build.ninja")} not found (run gn gen first)`);
    process.exit(2);
  }
  const plan = planNinjaGraph({ outDir, srcDir, rootTarget, milestone });
  writeFileSync(outputJson, JSON.stringify(plan, null, 2) + "\n");
  console.log(summarize(plan));
  if (plan.stats.overlapCount !== 0) {
    console.error(`graph-planner: overlapCount=${plan.stats.overlapCount} (must be 0)`);
    process.exit(1);
  }
}
