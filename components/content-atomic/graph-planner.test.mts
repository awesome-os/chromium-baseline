import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { planNinjaGraph } from "./graph-planner.mts";

function write(root: string, rel: string, text: string): void {
  const p = join(root, rel);
  mkdirSync(dirname(p), { recursive: true });
  writeFileSync(p, text);
}

function makeGraph(): { root: string; outDir: string } {
  const root = mkdtempSync(join(tmpdir(), "graph-planner-"));
  const outDir = join(root, "out", "atomic");
  write(root, "base/a.cc", "");
  write(root, "base/b.cc", "");
  write(root, "net/n.cc", "");
  write(root, "net/m.cc", "");
  write(root, "libs/libpthread.so.0", "");
  write(
    root,
    "out/atomic/build.ninja",
    [
      "rule cxx",
      "  command = cc",
      "subninja obj/base.ninja",
      "subninja obj/net.ninja",
      "subninja obj/content.ninja",
      "",
    ].join("\n"),
  );
  write(
    root,
    "out/atomic/obj/base.ninja",
    [
      "build obj/base/a.o: cxx ../../base/a.cc",
      "build obj/base/b.o: cxx ../../base/b.cc",
      "build ./libbase.so libbase.so.TOC: solink obj/base/a.o obj/base/b.o",
      "  libs = -lpthread",
      "",
    ].join("\n"),
  );
  write(
    root,
    "out/atomic/obj/net.ninja",
    [
      "build obj/net/n.o: cxx ../../net/n.cc",
      "build obj/net/m.o: cxx ../../net/m.cc",
      "build obj/net/libnetcore.a: alink obj/net/n.o",
      // continuation line, shared object a.o also listed here, TOC as implicit input
      "build ./libnet.so libnet.so.TOC: solink obj/net/libnetcore.a obj/net/m.o $",
      "    obj/base/a.o | ./libbase.so.TOC",
      "  solibs = ./libbase.so",
      "",
    ].join("\n"),
  );
  write(
    root,
    "out/atomic/obj/content.ninja",
    [
      "build obj/content/c.o: cxx ../../content/missing.cc",
      "build ./libcontent.so libcontent.so.TOC: solink obj/content/c.o | ./libnet.so.TOC ./libbase.so.TOC",
      "  solibs = ./libnet.so ./libbase.so",
      "  libs = -lnonexistent_test_lib -lpthread",
      "",
    ].join("\n"),
  );
  return { root, outDir };
}

test("planNinjaGraph builds waves, zero-overlap buckets, and audits", () => {
  const { root, outDir } = makeGraph();
  try {
    const opts = {
      outDir,
      srcDir: root,
      rootTarget: "//content/browser",
      milestone: "160.0",
      libDirs: [join(root, "libs")],
      tools: ["node", "definitely-not-a-tool-xyz"],
      pathDirs: [dirname(process.execPath)],
    };
    const plan = planNinjaGraph(opts);

    assert.equal(plan.ninjaFiles, 4);
    assert.equal(plan.waves.length, 3);
    const byName = new Map(plan.components.map((c) => [c.so, c]));
    assert.equal(byName.get("libbase.so")?.wave, 0);
    assert.equal(byName.get("libnet.so")?.wave, 1);
    assert.equal(byName.get("libcontent.so")?.wave, 2);
    assert.deepEqual(byName.get("libnet.so")?.upstream, ["libbase.so"]);
    assert.deepEqual(byName.get("libcontent.so")?.upstream, ["libbase.so", "libnet.so"]);

    // a.o is claimed by base and net -> owned by base (lower wave)
    assert.equal(byName.get("libbase.so")?.objects, 2);
    assert.equal(byName.get("libnet.so")?.objects, 2); // n.o via .a, m.o
    assert.equal(byName.get("libcontent.so")?.objects, 1);
    assert.equal(plan.stats.objects, 5);
    assert.equal(plan.stats.sharedObjects, 1);
    assert.equal(plan.stats.overlapCount, 0);
    assert.equal(plan.stats.cycleCount, 0);

    assert.match(byName.get("libbase.so")?.triplet ?? "", /^160\.0-[0-9a-f]{8}$/);
    assert.equal(planNinjaGraph(opts).components[0].triplet, plan.components[0].triplet);

    assert.ok(plan.audit.missingInputs.count >= 1);
    assert.ok(plan.audit.missingInputs.groups.some((g) => g.samples.some((s) => s.endsWith("content/missing.cc"))));
    assert.deepEqual(plan.audit.missingLibs, ["nonexistent_test_lib"]);
    assert.deepEqual(plan.audit.missingTools, ["definitely-not-a-tool-xyz"]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("planNinjaGraph splits large waves into buckets and keeps ownership disjoint", () => {
  const { root, outDir } = makeGraph();
  try {
    const plan = planNinjaGraph({
      outDir,
      srcDir: root,
      rootTarget: "//content/browser",
      maxObjectsPerBucket: 1,
      libDirs: [join(root, "libs")],
      tools: [],
    });
    assert.equal(plan.stats.objects, 5);
    assert.equal(plan.buckets.length, 5);
    assert.equal(plan.stats.overlapCount, 0);
    assert.ok(plan.buckets.every((b) => b.objectCount === 1));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("missing inputs under dropped upstreams are tagged with their B8G replacement", () => {
  const root = mkdtempSync(join(tmpdir(), "graph-planner-b8g-"));
  try {
    write(
      root,
      "out/atomic/build.ninja",
      [
        "build obj/bench/x.o: cxx ../../third_party/google_benchmark/src/src/benchmark.cc",
        "build obj/dawn/y.o: cxx ../../third_party/dawn/third_party/webgpu-cts/src/common/framework/data_cache.ts",
        "build obj/dawn/z.o: cxx ../../third_party/dawn/src/dawn/missing_but_not_replaced.cc",
        "build obj/fonts/f.o: cxx ../../third_party/test_fonts/test_fonts/Ahem.ttf",
        "",
      ].join("\n"),
    );
    const plan = planNinjaGraph({
      outDir: join(root, "out", "atomic"),
      srcDir: root,
      rootTarget: "//content/browser",
      libDirs: [],
      tools: [],
    });
    const tag = (group: string): string | undefined =>
      plan.audit.missingInputs.groups.find((g) => g.group === group)?.b8gReplacement;
    assert.equal(tag("third_party/google_benchmark"), "b8g_benchmarks");
    assert.equal(tag("third_party/test_fonts"), "b8g_test_fonts");
    // dawn group holds both a replaced (webgpu-cts) and an unrelated missing file; samples are sorted,
    // "third_party/dawn/src/..." sorts before "third_party/dawn/third_party/...", so both are in the sample list.
    assert.equal(tag("third_party/dawn"), "b8g_webgpu_cts");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("reachable closure excludes unreachable test-only component while full-graph audit still sees it", () => {
  const { root, outDir } = makeGraph();
  try {
    write(
      root,
      "out/atomic/build.ninja",
      [
        "rule cxx",
        "  command = cc",
        "subninja obj/base.ninja",
        "subninja obj/net.ninja",
        "subninja obj/content.ninja",
        "subninja obj/test_only.ninja",
        "",
      ].join("\n"),
    );
    write(
      root,
      "out/atomic/obj/test_only.ninja",
      [
        "build obj/test_only/t.o: cxx ../../test_only/missing_test.cc",
        "build ./libtest_only.so libtest_only.so.TOC: solink obj/test_only/t.o | ./libbase.so.TOC",
        "  solibs = ./libbase.so",
        "",
      ].join("\n"),
    );

    const plan = planNinjaGraph({
      outDir,
      srcDir: root,
      rootTarget: "//content/browser",
      closureRoots: ["libcontent.so"],
      libDirs: [join(root, "libs")],
      tools: [],
    });

    // Full-graph audit still sees both missing inputs and all 4 components.
    assert.equal(plan.components.length, 4);
    assert.equal(plan.stats.overlapCount, 0);
    assert.equal(plan.audit.missingInputs.count, 2);
    assert.ok(plan.audit.missingInputs.groups.some((g) => g.samples.some((s) => s.endsWith("test_only/missing_test.cc"))));

    // Reachable closure from libcontent.so excludes libtest_only.so and its missing input.
    // Reachable edges: 3 solinks (base, net, content) + 1 alink (libnetcore.a) + 5 cxx (.o) = 9.
    assert.equal(plan.stats.closureEdges, 9);
    assert.equal(plan.stats.closureComponents, 3);
    assert.equal(plan.stats.closureObjects, 5);
    assert.equal(plan.stats.closureMissingInputs, 1);

    // Default closureRoots derived from rootTarget ("//content/browser") matches libcontent.so as well.
    const defaultPlan = planNinjaGraph({
      outDir,
      srcDir: root,
      rootTarget: "//content/browser",
      libDirs: [join(root, "libs")],
      tools: [],
    });
    assert.equal(defaultPlan.stats.closureEdges, 9);
    assert.equal(defaultPlan.stats.closureComponents, 3);
    assert.equal(defaultPlan.stats.closureObjects, 5);
    assert.equal(defaultPlan.stats.closureMissingInputs, 1);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
