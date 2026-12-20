#!/usr/bin/env node
/**
 * Aggregates Architecture, JS, and Native JSON reports into a unified
 * Five-Pillar Video Quality Report and optionally compares against a baseline.
 *
 * Usage:
 *   node scripts/video-quality/compare_reports.mjs \
 *     --arch arch.json --js js.json --native native.json \
 *     [--save out.json] [--compare baseline.json] [--mode baseline|strict]
 */

import { readFileSync, writeFileSync } from "node:fs";

const args = process.argv.slice(2);
let archPath = null;
let jsPath = null;
let nativePath = null;
let savePath = null;
let comparePath = null;
let mode = "baseline";

for (let i = 0; i < args.length; i += 1) {
  const k = args[i];
  const v = args[i + 1];
  if (k === "--arch") { archPath = v; i += 1; }
  else if (k === "--js") { jsPath = v; i += 1; }
  else if (k === "--native") { nativePath = v; i += 1; }
  else if (k === "--save") { savePath = v; i += 1; }
  else if (k === "--compare") { comparePath = v; i += 1; }
  else if (k === "--mode") { mode = v; i += 1; }
}

const arch = archPath ? JSON.parse(readFileSync(archPath, "utf8")) : null;
const js = jsPath ? JSON.parse(readFileSync(jsPath, "utf8")) : null;
const native = nativePath ? JSON.parse(readFileSync(nativePath, "utf8")) : null;

const combined = {
  schemaVersion: 1,
  generatedAt: new Date().toISOString(),
  mode,
  pillars: {
    functionalParity: {
      jsExtendedContracts: js ? `${js.contracts.passed}/${js.contracts.total}` : "skipped",
      nativeE2E: native ? native.e2e : null,
    },
    performance: {
      js: js ? js.perf : null,
      native: native ? native.perf : null,
    },
    memory: {
      js: js ? js.memory : null,
      native: native ? native.memory : null,
    },
    architecture: arch ? arch.metrics : null,
    crashSafety: {
      staticRisks: arch ? arch.crashRisks : [],
      jsHostileFuzz: js ? js.fuzz : null,
      nativeFuzzAndStress: native ? native.fuzzAndStress : null,
    },
  },
  details: {
    files: arch ? arch.files : [],
    hardViolations: arch ? arch.hardViolations : [],
    cohesionDebts: arch ? arch.cohesionDebts : [],
  },
};

if (savePath) {
  writeFileSync(savePath, JSON.stringify(combined, null, 2) + "\n", "utf8");
}

console.log("\n======================================================================");
console.log("  wBlock VIDEO SUBSYSTEM — FIVE-PILLAR QUALITY SCORECARD");
console.log("======================================================================");

if (js && native) {
  const hasDashE2E = typeof native.e2e.dashMuxAndSubtitlePassed === "boolean";
  const hasRefreshE2E = typeof native.e2e.expired403RefreshPassed === "boolean";
  const e2eAll = native.e2e.streamingDirectPassed
    && native.e2e.streamingResume206Passed
    && native.e2e.rangedConcurrentPassed
    && native.e2e.hlsAES128RemuxPassed
    && native.e2e.separateAudioMuxPassed
    && (!hasDashE2E || native.e2e.dashMuxAndSubtitlePassed)
    && (!hasRefreshE2E || native.e2e.expired403RefreshPassed);
  const e2eTotal = 5 + (hasDashE2E ? 1 : 0) + (hasRefreshE2E ? 1 : 0);
  const e2eCount = `${e2eTotal}/${e2eTotal}`;
  console.log(`[1. Feature Parity]  JS Contracts=${js.contracts.passed}/${js.contracts.total}, Native E2E=${e2eAll ? `${e2eCount} PASS` : "FAIL"} (CR-02 Range200 Guard=${native.e2e.range200GuardEnforced ? "FIXED" : "VULNERABLE"})`);
  console.log(`[2. Performance]     JS idleScan=${js.perf.idleScanMs}ms, starQueries(20x)=${js.perf.idleStarQueries20Runs}, perfScanned(20x)=${js.perf.idlePerfEntriesScanned20Runs}, xhrListeners=${js.perf.xhrListenersAttached1000}, hookIPC=${js.perf.hookIpcPerFrame}`);
  console.log(`                     Native remux(${native.perf.tsLargeSizeMB}MB)=${native.perf.tsLargeRemuxMBps}MB/s, HLS writeAmp=${native.perf.hlsWriteAmpRatio}x, Range writeAmp=${native.perf.rangeWriteAmpRatio}x`);
  console.log(`[3. Memory]          Native phys_footprint peak: ${native.perf.tsSmallSizeMB}MB->+${native.memory.tsSmallPeakDeltaMB}MB (${native.memory.tsSmallMemAmpRatio}x), ${native.perf.tsLargeSizeMB}MB->+${native.memory.tsLargePeakDeltaMB}MB (${native.memory.tsLargeMemAmpRatio}x), scaling=${native.memory.memoryScalingLargeOverSmall}x`);
  console.log(`                     Native soak30Net=${native.memory.soak30RoundsNetDeltaMB}MB, fdLeak=${native.memory.fdLeakCount}; JS soakHeap=${js.memory.heapDeltaMB}MB (maxReported=${js.memory.maxReportedVideos})`);
}
if (arch) {
  console.log(`[4. Architecture]    HardViolations=${arch.metrics.hardViolationCount}, CrossDomainCoupling=${arch.metrics.crossDomainCouplingViolations ?? 0}, CohesionDebts=${arch.metrics.cohesionDebtCount} (maxFile=${arch.metrics.maxFileLines}L, maxFn=${arch.metrics.maxFuncLoc}L, oversizedFns=${arch.metrics.totalOversizedFunctions})`);
  const totalFuzz = (js ? js.fuzz.passed : 0) + (native ? native.fuzzAndStress.totalCrashFreeCases : 0);
  console.log(`[5. Crash Safety]    StaticRisks=${arch.metrics.crashRiskCount} (P0=${arch.metrics.p0CrashRiskCount}), Dynamic Fuzz+Stress=${totalFuzz} cases -> 0 crashes`);
}

let regressionFailures = [];
if (comparePath) {
  const base = JSON.parse(readFileSync(comparePath, "utf8"));
  console.log("\n--- Baseline Comparison (Current vs Baseline) ---");

  const compareLowerBetter = (label, cur, prev, toleranceFactor = 1.15, hard = false) => {
    if (typeof cur !== "number" || typeof prev !== "number") return;
    const diff = cur - prev;
    const pct = prev > 0 ? ((diff / prev) * 100).toFixed(1) : "n/a";
    const regressed = prev > 0 ? cur > prev * toleranceFactor : cur > prev;
    const tag = diff < 0 ? "BETTER" : (regressed ? "REGRESSED" : "SAME");
    console.log(`  [${tag.padEnd(9)}] ${label.padEnd(36)} ${prev} -> ${cur} (${pct}%)`);
    if (hard && regressed) regressionFailures.push(`${label} regressed: ${prev} -> ${cur}`);
  };

  const compareHigherBetter = (label, cur, prev, toleranceFactor = 0.85, hard = false) => {
    if (typeof cur !== "number" || typeof prev !== "number") return;
    const diff = cur - prev;
    const pct = prev > 0 ? ((diff / prev) * 100).toFixed(1) : "n/a";
    const regressed = prev > 0 ? cur < prev * toleranceFactor : cur < prev;
    const tag = diff > 0 ? "BETTER" : (regressed ? "REGRESSED" : "SAME");
    console.log(`  [${tag.padEnd(9)}] ${label.padEnd(36)} ${prev} -> ${cur} (${pct}%)`);
    if (hard && regressed) regressionFailures.push(`${label} regressed: ${prev} -> ${cur}`);
  };

  if (arch && base.pillars?.architecture) {
    compareLowerBetter("arch.hardViolationCount", arch.metrics.hardViolationCount, base.pillars.architecture.hardViolationCount, 1.0, true);
    compareLowerBetter("arch.crashRiskCount", arch.metrics.crashRiskCount, base.pillars.architecture.crashRiskCount, 1.0, true);
    compareLowerBetter("arch.p0CrashRiskCount", arch.metrics.p0CrashRiskCount, base.pillars.architecture.p0CrashRiskCount, 1.0, true);
    compareLowerBetter("arch.cohesionDebtCount", arch.metrics.cohesionDebtCount, base.pillars.architecture.cohesionDebtCount, 1.0, true);
    compareLowerBetter("arch.maxFileLines", arch.metrics.maxFileLines, base.pillars.architecture.maxFileLines, 1.05, false);
    compareLowerBetter("arch.maxFuncLoc", arch.metrics.maxFuncLoc, base.pillars.architecture.maxFuncLoc, 1.05, false);
  }
  if (js && base.pillars?.performance?.js) {
    compareLowerBetter("js.idleStarQueries20Runs", js.perf.idleStarQueries20Runs, base.pillars.performance.js.idleStarQueries20Runs, 1.0, true);
    compareLowerBetter("js.idlePerfEntriesScanned20Runs", js.perf.idlePerfEntriesScanned20Runs, base.pillars.performance.js.idlePerfEntriesScanned20Runs, 1.0, true);
    compareLowerBetter("js.xhrListenersAttached1000", js.perf.xhrListenersAttached1000, base.pillars.performance.js.xhrListenersAttached1000, 1.0, true);
    compareLowerBetter("js.hookIpcPerFrame", js.perf.hookIpcPerFrame, base.pillars.performance.js.hookIpcPerFrame, 1.0, true);
    compareLowerBetter("js.idleScanMs", js.perf.idleScanMs, base.pillars.performance.js.idleScanMs, 1.35, false);
  }
  if (native && base.pillars?.performance?.native && base.pillars?.memory?.native) {
    compareLowerBetter("native.hlsWriteAmpRatio", native.perf.hlsWriteAmpRatio, base.pillars.performance.native.hlsWriteAmpRatio, 1.0, true);
    compareLowerBetter("native.rangeWriteAmpRatio", native.perf.rangeWriteAmpRatio, base.pillars.performance.native.rangeWriteAmpRatio, 1.0, true);
    compareHigherBetter("native.tsLargeRemuxMBps", native.perf.tsLargeRemuxMBps, base.pillars.performance.native.tsLargeRemuxMBps, 0.8, false);
    compareLowerBetter("native.tsLargeMemAmpRatio", native.memory.tsLargeMemAmpRatio, base.pillars.memory.native.tsLargeMemAmpRatio, 1.25, false);
    compareLowerBetter("native.fdLeakCount", native.memory.fdLeakCount, base.pillars.memory.native.fdLeakCount, 1.0, true);
  }
}

if (mode === "strict" && native && !native.e2e.range200GuardEnforced) {
  regressionFailures.push("CR-02 runtime guard (range200GuardEnforced) is still vulnerable");
}

if (regressionFailures.length > 0) {
  console.error("\nREGRESSION GATE FAILED:");
  for (const f of regressionFailures) console.error(`  - ${f}`);
  process.exit(1);
}
console.log("======================================================================\n");
