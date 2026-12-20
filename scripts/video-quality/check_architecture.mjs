#!/usr/bin/env node
/**
 * Architecture Cohesion, Coupling & Static Crash-Risk Gate for wBlock Video Subsystem.
 *
 * Proves:
 *  - Pillar 4 (High Cohesion / Low Coupling): file LOC budgets, oversized function counts,
 *    cyclomatic complexity, strict layer & subsystem isolation, AGENTS.md compliance.
 *  - Pillar 5 (Static Crash Safety): detects real crash/OOM/race anti-patterns (CR-01..CR-05,
 *    PERF-03, force unwraps, @unchecked Sendable).
 *
 * Usage:
 *   node scripts/video-quality/check_architecture.mjs [--mode baseline|strict] [--json out.json]
 */

import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "../..");

const args = process.argv.slice(2);
let mode = "baseline";
let jsonOut = null;
for (let i = 0; i < args.length; i += 1) {
  if (args[i] === "--mode" && args[i + 1]) {
    mode = args[i + 1];
    i += 1;
  } else if (args[i] === "--json" && args[i + 1]) {
    jsonOut = args[i + 1];
    i += 1;
  }
}

const VIDEO_FILE_RE = /(video|m3u8|dash|mpegts|remux|demux|sniffer|webvtt|cobalt|media.*engine|media.*descriptor|media.*codec)/i;
const VIDEO_DOMAIN_DIRS = new Set([
  "VideoShared",
  "VideoSniffing",
  "VideoDownloading",
  "VideoPlayback",
  "VideoIntegration",
  "video-sniffer",
]);

function classifyDomain(relPath) {
  const parts = relPath.split("/");
  if (parts.includes("VideoShared")) return "shared";
  if (parts.includes("VideoSniffing") || parts.includes("video-sniffer")) return "sniffing";
  if (parts.includes("VideoDownloading")) return "downloading";
  if (parts.includes("VideoPlayback")) return "playback";
  if (parts.includes("VideoIntegration")) return "integration";
  return "unassigned";
}

function listMatchingFiles(relDir, ext) {
  const full = path.join(repoRoot, relDir);
  if (!existsSync(full)) return [];
  const results = [];
  const walk = (dir, insideDomainDir = false) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const p = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name === "singlefile" || entry.name === "scriptlets") continue;
        walk(p, insideDomainDir || VIDEO_DOMAIN_DIRS.has(entry.name));
      } else if (entry.name.endsWith(ext) && (insideDomainDir || VIDEO_FILE_RE.test(entry.name))) {
        results.push(path.relative(repoRoot, p));
      }
    }
  };
  walk(full);
  return results.sort();
}

const coreSwiftFiles = listMatchingFiles("wBlockCoreService", ".swift");
const uiSwiftFiles = listMatchingFiles("wBlock", ".swift");
const jsSourceFiles = listMatchingFiles("extension-src", ".js");
const allTrackedFiles = [...coreSwiftFiles, ...uiSwiftFiles, ...jsSourceFiles];

function stripCommentsAndStringsForMetrics(source, isSwift) {
  const out = [];
  const n = source.length;
  let i = 0;

  const isRegexStart = () => {
    for (let k = out.length - 1; k >= 0; k -= 1) {
      const ch = out[k];
      if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r") continue;
      return "(=,:[!&|?;{+-*~%^<>".includes(ch);
    }
    return true;
  };

  while (i < n) {
    const ch = source[i];
    const next = i + 1 < n ? source[i + 1] : "";

    // Line comment
    if (ch === "/" && next === "/") {
      i += 2;
      while (i < n && source[i] !== "\n") i += 1;
      continue;
    }

    // Block comment (nested in Swift, non-nested in JS)
    if (ch === "/" && next === "*") {
      i += 2;
      let depth = 1;
      while (i < n && depth > 0) {
        if (isSwift && source[i] === "/" && source[i + 1] === "*") {
          depth += 1;
          i += 2;
        } else if (source[i] === "*" && source[i + 1] === "/") {
          depth -= 1;
          i += 2;
        } else {
          if (source[i] === "\n") out.push("\n");
          i += 1;
        }
      }
      continue;
    }

    // Swift triple-quoted string
    if (isSwift && ch === '"' && source[i + 1] === '"' && source[i + 2] === '"') {
      out.push('""');
      i += 3;
      while (i < n) {
        if (source[i] === '"' && source[i + 1] === '"' && source[i + 2] === '"') {
          i += 3;
          break;
        }
        if (source[i] === "\n") out.push("\n");
        i += 1;
      }
      continue;
    }

    // String literal (single-line for Swift `"`, or JS `"` / `'`)
    if (ch === '"' || (!isSwift && ch === "'")) {
      const quote = ch;
      out.push(quote, quote);
      i += 1;
      while (i < n) {
        const c = source[i];
        if (c === "\n") {
          // Single-line string never crosses newline; recover cleanly if unbalanced.
          out.push("\n");
          i += 1;
          break;
        }
        if (c === "\\") {
          if (isSwift && source[i + 1] === "(") {
            // Skip Swift string interpolation balanced parens (may contain nested quotes).
            i += 2;
            let pDepth = 1;
            while (i < n && pDepth > 0) {
              const ic = source[i];
              if (ic === "\\") { i += 2; continue; }
              if (ic === '"') {
                i += 1;
                while (i < n && source[i] !== '"' && source[i] !== "\n") {
                  if (source[i] === "\\") i += 2;
                  else i += 1;
                }
                if (i < n && source[i] === '"') i += 1;
                continue;
              }
              if (ic === "(") pDepth += 1;
              else if (ic === ")") pDepth -= 1;
              if (ic === "\n") out.push("\n");
              i += 1;
            }
            continue;
          }
          i += 2;
          continue;
        }
        if (c === quote) {
          i += 1;
          break;
        }
        i += 1;
      }
      continue;
    }

    // JS template literal
    if (!isSwift && ch === "`") {
      out.push("``");
      i += 1;
      while (i < n) {
        const c = source[i];
        if (c === "\\") { i += 2; continue; }
        if (c === "$" && source[i + 1] === "{") {
          i += 2;
          let bDepth = 1;
          while (i < n && bDepth > 0) {
            const ic = source[i];
            if (ic === "\\") { i += 2; continue; }
            if (ic === "{") bDepth += 1;
            else if (ic === "}") bDepth -= 1;
            if (ic === "\n") out.push("\n");
            i += 1;
          }
          continue;
        }
        if (c === "\n") out.push("\n");
        if (c === "`") { i += 1; break; }
        i += 1;
      }
      continue;
    }

    // JS regex literal
    if (!isSwift && ch === "/" && next !== "/" && next !== "*" && isRegexStart()) {
      out.push("/r/");
      i += 1;
      let inClass = false;
      while (i < n) {
        const c = source[i];
        if (c === "\n") { out.push("\n"); i += 1; break; }
        if (c === "\\") { i += 2; continue; }
        if (c === "[") inClass = true;
        else if (c === "]") inClass = false;
        else if (c === "/" && !inClass) {
          i += 1;
          while (i < n && /[a-z]/i.test(source[i])) i += 1;
          break;
        }
        i += 1;
      }
      continue;
    }

    out.push(ch);
    i += 1;
  }
  return out.join("");
}

function analyzeFile(relPath) {
  const fullPath = path.join(repoRoot, relPath);
  const raw = readFileSync(fullPath, "utf8");
  const lines = raw.split(/\r?\n/);
  const isSwift = relPath.endsWith(".swift");
  const cleaned = stripCommentsAndStringsForMetrics(raw, isSwift);
  const cleanedLines = cleaned.split(/\r?\n/);

  let codeLoc = 0;
  for (const l of cleanedLines) {
    if (l.trim().length > 0) codeLoc += 1;
  }

  // Track functions/methods by brace matching.
  const funcStartRe = isSwift
    ? /^\s*(?:(?:public|internal|private|fileprivate|open|static|class|override|mutating|nonisolated|@MainActor)\s+)*(?:func|init)\b/
    : /^\s*(?:async\s+)?function\s+\w+\s*\(|^\s*(?:const|let|var)\s+\w+\s*=\s*(?:async\s*)?\([^)]*\)\s*=>\s*\{/;

  const functions = [];
  for (let i = 0; i < cleanedLines.length; i += 1) {
    const line = cleanedLines[i];
    if (!funcStartRe.test(line)) continue;
    // Find opening brace within next 12 lines (multiline Swift signatures).
    let openLine = -1;
    let depth = 0;
    for (let j = i; j < Math.min(cleanedLines.length, i + 15); j += 1) {
      for (const ch of cleanedLines[j]) {
        if (ch === "{") {
          if (openLine === -1) openLine = j;
          depth += 1;
        } else if (ch === "}") {
          depth -= 1;
        }
      }
      if (openLine !== -1) {
        if (depth <= 0) {
          functions.push({
            name: lines[i].trim().slice(0, 80),
            startLine: i + 1,
            endLine: j + 1,
            loc: j - i + 1,
          });
          openLine = -2;
        }
        break;
      }
    }
    if (openLine >= 0) {
      let endLine = openLine;
      for (let j = openLine + 1; j < cleanedLines.length; j += 1) {
        for (const ch of cleanedLines[j]) {
          if (ch === "{") depth += 1;
          else if (ch === "}") depth -= 1;
        }
        if (depth <= 0) {
          endLine = j;
          break;
        }
      }
      const bodySlice = cleanedLines.slice(i, endLine + 1).join("\n");
      const branchMatches = bodySlice.match(/\b(?:if|else\s+if|for|while|case|catch|guard)\b|&&|\|\||\?\?/g) || [];
      functions.push({
        name: lines[i].trim().slice(0, 80),
        startLine: i + 1,
        endLine: endLine + 1,
        loc: endLine - i + 1,
        complexity: 1 + branchMatches.length,
      });
    }
  }

  const maxFuncLoc = functions.reduce((m, f) => Math.max(m, f.loc), 0);
  const maxComplexity = functions.reduce((m, f) => Math.max(m, f.complexity || 1), 1);
  const oversizedFunctions = functions.filter((f) => f.loc > 100);

  const imports = isSwift
    ? (raw.match(/^(?:internal |public |private |@testable )?import\s+([A-Za-z0-9_.]+)/gm) || [])
        .map((m) => m.replace(/^.*import\s+/, "").trim())
    : [];

  const declaredSymbols = isSwift
    ? [...new Set(
        [...cleaned.matchAll(/^(?:public |internal |open |final |@MainActor |nonisolated )*(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z0-9_]+)/gm)]
          .map((m) => m[1])
      )]
    : [];

  return {
    path: relPath,
    layer: relPath.startsWith("wBlockCoreService/")
      ? "core"
      : relPath.startsWith("wBlock/")
        ? "ui"
        : "extension",
    domain: classifyDomain(relPath),
    totalLines: lines.length,
    codeLoc,
    functionCount: functions.length,
    maxFuncLoc,
    maxComplexity,
    oversizedFunctions,
    imports,
    declaredSymbols,
    raw,
    cleaned,
  };
}

const fileReports = allTrackedFiles.map(analyzeFile);
const byPath = new Map(fileReports.map((r) => [r.path, r]));

// --- Hard Architectural Invariants (MUST PASS in ALL modes) ---
const hardViolations = [];
const addHard = (id, file, detail) => hardViolations.push({ id, file, detail });

// Build Swift symbol ownership table across domains for cross-domain coupling gate.
const symbolOwnerByDomain = new Map();
for (const rep of fileReports.filter((r) => r.path.endsWith(".swift"))) {
  for (const sym of rep.declaredSymbols) {
    if (!symbolOwnerByDomain.has(sym)) {
      symbolOwnerByDomain.set(sym, { domain: rep.domain, file: rep.path });
    }
  }
}

const ALLOWED_DOMAIN_DEPS = {
  shared: new Set(["shared"]),
  sniffing: new Set(["sniffing", "shared"]),
  downloading: new Set(["downloading", "shared"]),
  playback: new Set(["playback"]),
  integration: new Set(["integration", "sniffing", "downloading", "playback", "shared"]),
};

let crossDomainCouplingViolations = 0;

for (const rep of fileReports) {
  const base = path.basename(rep.path);

  // 0. Every video file must live inside an explicit domain directory.
  if (rep.domain === "unassigned") {
    crossDomainCouplingViolations += 1;
    addHard("ARCH-DOMAIN-00", rep.path, "Video file must reside in VideoShared, VideoSniffing, VideoDownloading, VideoPlayback, VideoIntegration, or extension-src/video-sniffer");
  } else if (rep.path.endsWith(".swift")) {
    const allowed = ALLOWED_DOMAIN_DEPS[rep.domain];
    for (const [sym, owner] of symbolOwnerByDomain.entries()) {
      if (owner.file === rep.path || allowed.has(owner.domain)) continue;
      if (new RegExp(`\\b${sym}\\b`).test(rep.cleaned)) {
        crossDomainCouplingViolations += 1;
        addHard(
          "ARCH-DOMAIN-ISO",
          rep.path,
          `Domain '${rep.domain}' must not reference '${sym}' owned by domain '${owner.domain}' (${owner.file})`
        );
      }
    }
  }

  // 0b. Core domain framework isolation invariants.
  if (rep.layer === "core") {
    if (rep.domain === "shared") {
      for (const f of ["WebKit", "AVFoundation", "AVKit", "CommonCrypto", "CryptoKit", "WBEngine", "SwiftUI", "AppKit", "UIKit"]) {
        if (rep.imports.includes(f)) addHard("ARCH-DOMAIN-FW", rep.path, `VideoShared core must not import ${f}`);
      }
    } else if (rep.domain === "sniffing") {
      for (const f of ["AVFoundation", "AVKit", "CommonCrypto", "CryptoKit", "WBEngine"]) {
        if (rep.imports.includes(f)) addHard("ARCH-DOMAIN-FW", rep.path, `VideoSniffing core must not import ${f}`);
      }
    } else if (rep.domain === "downloading") {
      for (const f of ["WebKit", "AVKit"]) {
        if (rep.imports.includes(f)) addHard("ARCH-DOMAIN-FW", rep.path, `VideoDownloading core must not import ${f}`);
      }
    } else if (rep.domain === "playback") {
      for (const f of ["WebKit", "CommonCrypto", "CryptoKit", "WBEngine"]) {
        if (rep.imports.includes(f)) addHard("ARCH-DOMAIN-FW", rep.path, `VideoPlayback core must not import ${f}`);
      }
    } else if (rep.domain === "integration") {
      for (const heavy of ["AVAssetWriter", "XMLParser", "WKWebView", "MPEGTSDemuxer", "FileHandle(forWritingTo:"]) {
        if (rep.cleaned.includes(heavy)) {
          addHard("ARCH-DOMAIN-GLUE", rep.path, `VideoIntegration glue must not contain low-level engine primitive ${heavy}`);
        }
      }
    }
  }

  // 1. Pure media codec/parser modules must have zero UI/WebKit/Manager/Persistence coupling.
  if (/^(M3U8|DASH|MPEGTS|SampleBuffer|MediaMuxer|MediaDescriptor|WebVTTSubtitle|VideoRemuxer|StreamingTSRemux)/i.test(base) && rep.layer === "core") {
    for (const forbiddenImport of ["SwiftUI", "AppKit", "UIKit", "WebKit"]) {
      if (rep.imports.includes(forbiddenImport)) {
        addHard("ARCH-LAYER-01", rep.path, `Pure media module must not import ${forbiddenImport}`);
      }
    }
    for (const forbiddenSym of ["VideoDownloadManager", "UserDefaults", "GroupIdentifier", "WKWebView"]) {
      if (rep.cleaned.includes(forbiddenSym)) {
        addHard("ARCH-LAYER-02", rep.path, `Pure media module must not reference ${forbiddenSym}`);
      }
    }
  }

  // 2. Video core modules must stay decoupled from adblock/userscript/zapper/saved-page subsystems.
  if (rep.layer === "core") {
    for (const unrelated of ["FilterListManager", "UserScriptManager", "SavedPageManager", "Zapper", "ProtobufDataManager"]) {
      if (rep.cleaned.includes(unrelated)) {
        addHard("ARCH-ISOLATION-01", rep.path, `Video core module references unrelated subsystem ${unrelated}`);
      }
    }
  }

  // 3. UI layer must not reach into low-level codecs, CommonCrypto, or raw file writing.
  if (rep.layer === "ui") {
    if (rep.imports.includes("CommonCrypto")) {
      addHard("ARCH-UI-01", rep.path, "UI layer must not import CommonCrypto");
    }
    for (const lowLevel of ["MPEGTSDemuxer", "AVAssetWriter", "FileHandle(forWritingTo:"]) {
      if (rep.cleaned.includes(lowLevel)) {
        addHard("ARCH-UI-02", rep.path, `UI layer must not directly touch low-level ${lowLevel}`);
      }
    }
    // 4. AGENTS.md mandatory cross-SDK rule: never use SwiftUI VideoPlayer / _AVKit_SwiftUI.
    if (rep.cleaned.includes("_AVKit_SwiftUI") || /\bVideoPlayer\s*\(/.test(rep.cleaned)) {
      addHard("AGENTS-AVKIT-01", rep.path, "Forbidden SwiftUI VideoPlayer / _AVKit_SwiftUI detected (AGENTS.md rule #2)");
    }
  }
}

// 5. AGENTS.md rule #1: verify scripts do not build x86_64 macOS binaries.
for (const scriptRel of ["scripts/build-dmg.sh", "scripts/package-adhoc-macos.sh"]) {
  const p = path.join(repoRoot, scriptRel);
  if (existsSync(p)) {
    const src = readFileSync(p, "utf8");
    const nonComment = src.split(/\r?\n/).filter((l) => !l.trim().startsWith("#")).join("\n");
    if (/\bx86_64\b/.test(nonComment)) {
      addHard("AGENTS-ARM64-01", scriptRel, "macOS packaging script contains x86_64 reference (AGENTS.md rule #1)");
    }
  }
}

// 6. Minified extension artifacts exist & pass Node syntax check.
for (const resRel of [
  "wBlock Scripts (iOS)/Resources/video-sniffer.js",
  "wBlock Scripts (iOS)/Resources/video-sniffer-page.js",
]) {
  const full = path.join(repoRoot, resRel);
  if (!existsSync(full)) {
    addHard("EXT-ARTIFACT-01", resRel, "Missing shipped Safari extension resource artifact");
  } else {
    try {
      execFileSync(process.execPath, ["--check", full], { stdio: "pipe" });
    } catch (err) {
      addHard("EXT-ARTIFACT-02", resRel, `Shipped extension artifact failed syntax check: ${err.message}`);
    }
  }
}

// --- Static Crash & Anti-Pattern Audit (tracked as debt in baseline, hard fail in strict) ---
const crashRisks = [];
const addRisk = (id, severity, file, detail) => crashRisks.push({ id, severity, file, detail });

// Scan ALL core Swift files so splitting files never bypasses CR-01..CR-05 / PERF-03 audits.
for (const rep of fileReports.filter((r) => r.layer === "core" && r.path.endsWith(".swift"))) {
  // CR-01: requestMediaDataWhenReady + group.leave() without an idempotent guard flag
  const hasReqMedia = rep.cleaned.includes("requestMediaDataWhenReady");
  const hasGroupLeave = rep.cleaned.includes("group.leave()");
  const hasIdempotentGuard = /didFinish|isFinished|finished\s*=\s*true|videoFinished|audioFinished/.test(rep.cleaned);
  if (hasReqMedia && hasGroupLeave && !hasIdempotentGuard) {
    addRisk(
      "CR-01",
      "P0",
      rep.path,
      "AVAssetWriterInput.requestMediaDataWhenReady calls group.leave() without an idempotent finish guard (double-leave EXC_BREAKPOINT risk)"
    );
  }
  // CR-03: exportComposition / AVAssetWriter continuation missing withTaskCancellationHandler
  if (rep.cleaned.includes("exportAsynchronously") && !rep.cleaned.includes("withTaskCancellationHandler")) {
    addRisk(
      "CR-03",
      "P1",
      rep.path,
      "AVAssetExportSession / AVAssetWriter continuation lacks withTaskCancellationHandler (leaks work/handles on task cancel)"
    );
  }
  // PERF-03: silent re-encode fallback
  if (rep.cleaned.includes("AVAssetExportPresetHighestQuality")) {
    addRisk(
      "PERF-03",
      "P1",
      rep.path,
      "Silent fallback to AVAssetExportPresetHighestQuality triggers slow lossy full re-encode"
    );
  }
  // CR-02: byteRange != nil without verifying HTTP 206 Partial Content
  const fetchFnIdx = rep.cleaned.indexOf("func fetchDataWithRetry");
  if (fetchFnIdx >= 0) {
    const slice = rep.cleaned.slice(fetchFnIdx, fetchFnIdx + 1200);
    const has206Guard = slice.includes("206")
      || (slice.includes("fetchValidatedRangeChunk") && rep.cleaned.includes("statusCode == 206"));
    if (slice.includes("byteRange") && !has206Guard) {
      addRisk(
        "CR-02",
        "P0",
        rep.path,
        "fetchDataWithRetry accepts HTTP 200 when byteRange != nil instead of enforcing 206 Partial Content (multi-GB OOM & corruption risk)"
      );
    }
  }
  // CR-05: ChunkedStreamingDownloader mutating/closing fileHandle without lock sync on cancel
  const streamIdx = rep.cleaned.indexOf("class ChunkedStreamingDownloader");
  if (streamIdx >= 0) {
    const slice = rep.cleaned.slice(streamIdx);
    const onCancelIdx = slice.indexOf("onCancel:");
    const didReceiveIdx = slice.indexOf("didReceive data:");
    if (onCancelIdx >= 0 && didReceiveIdx >= 0) {
      const didReceiveBody = slice.slice(didReceiveIdx, didReceiveIdx + 1200);
      if (didReceiveBody.includes("fileHandle") && !didReceiveBody.includes("lock.lock()")) {
        addRisk(
          "CR-05",
          "P1",
          rep.path,
          "ChunkedStreamingDownloader writes fileHandle in didReceive without lock synchronization against onCancel teardown"
        );
      }
    }
  }
  // CR-04: finishIfActive clears continuation before awaiting fetchAllCookies without re-checking cancellation
  const finIdx = rep.cleaned.indexOf("func finishIfActive");
  if (finIdx >= 0) {
    const slice = rep.cleaned.slice(finIdx, finIdx + 900);
    if (slice.includes("continuation = nil") && slice.includes("await fetchAllCookies()") && !slice.includes("isCancelled")) {
      addRisk(
        "CR-04",
        "P1",
        rep.path,
        "finishIfActive clears continuation before awaiting fetchAllCookies without re-checking cancellation"
      );
    }
  }
}

// Count force unwraps & @unchecked Sendable across all video Swift files.
let forceUnwrapCount = 0;
let uncheckedSendableCount = 0;
const forceUnwrapHits = [];

for (const rep of fileReports.filter((r) => r.path.endsWith(".swift"))) {
  const lines = rep.cleaned.split(/\r?\n/);
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    if (/\b(?:try!|as!|fatalError|preconditionFailure)\b|\bbaseAddress!/.test(line)) {
      forceUnwrapCount += 1;
      forceUnwrapHits.push(`${rep.path}:${i + 1}`);
    }
    if (line.includes("@unchecked Sendable")) {
      uncheckedSendableCount += 1;
    }
  }
}
if (forceUnwrapCount > 0) {
  addRisk("SAFE-FORCE-UNWRAP", "P2", forceUnwrapHits.join(", "), `Found ${forceUnwrapCount} force-unwrap/trap pattern(s)`);
}

// --- Cohesion Budgets (tracked in baseline, enforced in strict) ---
const BUDGETS = {
  coreMaxLines: 550,
  uiMaxLines: 550,
  extensionMaxLines: 500,
  maxOversizedFunctions: 0,
};

const cohesionDebts = [];
for (const rep of fileReports) {
  const limit = rep.layer === "core"
    ? BUDGETS.coreMaxLines
    : rep.layer === "ui"
      ? BUDGETS.uiMaxLines
      : BUDGETS.extensionMaxLines;
  if (rep.totalLines > limit) {
    cohesionDebts.push({
      id: "COH-FILE-LOC",
      file: rep.path,
      actual: rep.totalLines,
      limit,
      detail: `${rep.path} has ${rep.totalLines} lines (target <= ${limit})`,
    });
  }
  for (const fn of rep.oversizedFunctions) {
    cohesionDebts.push({
      id: "COH-FUNC-LOC",
      file: `${rep.path}:${fn.startLine}`,
      actual: fn.loc,
      limit: 100,
      detail: `Oversized function (${fn.loc} lines, complexity ${fn.complexity}): ${fn.name}`,
    });
  }
}

const totalOversizedFunctions = fileReports.reduce((s, r) => s + r.oversizedFunctions.length, 0);
const maxFileLines = fileReports.reduce((m, r) => Math.max(m, r.totalLines), 0);
const maxFuncLoc = fileReports.reduce((m, r) => Math.max(m, r.maxFuncLoc), 0);
const maxComplexity = fileReports.reduce((m, r) => Math.max(m, r.maxComplexity), 0);

const domainCounts = fileReports.reduce((acc, r) => {
  acc[r.domain] = (acc[r.domain] || 0) + 1;
  return acc;
}, {});

const summary = {
  mode,
  trackedFilesCount: fileReports.length,
  domainCounts,
  metrics: {
    maxFileLines,
    maxFuncLoc,
    maxComplexity,
    totalOversizedFunctions,
    cohesionDebtCount: cohesionDebts.length,
    hardViolationCount: hardViolations.length,
    crossDomainCouplingViolations,
    crashRiskCount: crashRisks.length,
    p0CrashRiskCount: crashRisks.filter((r) => r.severity === "P0").length,
    forceUnwrapCount,
    uncheckedSendableCount,
  },
  files: fileReports.map((r) => ({
    path: r.path,
    layer: r.layer,
    domain: r.domain,
    totalLines: r.totalLines,
    codeLoc: r.codeLoc,
    functionCount: r.functionCount,
    maxFuncLoc: r.maxFuncLoc,
    maxComplexity: r.maxComplexity,
    oversizedFunctionCount: r.oversizedFunctions.length,
    imports: r.imports,
  })),
  hardViolations,
  crashRisks,
  cohesionDebts,
};

if (jsonOut) {
  writeFileSync(jsonOut, JSON.stringify(summary, null, 2) + "\n", "utf8");
}

console.log("=== [Pillar 4 & 5-Static] Architecture Cohesion, Coupling & Crash-Risk Audit ===");
console.log(`Tracked video files: ${fileReports.length} (domains: ${Object.entries(domainCounts).map(([k, v]) => `${k}=${v}`).join(", ")})`);
for (const f of summary.files) {
  console.log(
    `  [${f.layer.padEnd(9)}|${f.domain.padEnd(11)}] ${f.path.padEnd(62)} lines=${String(f.totalLines).padStart(4)} code=${String(f.codeLoc).padStart(4)} funcs=${String(f.functionCount).padStart(3)} maxFn=${String(f.maxFuncLoc).padStart(3)} maxCC=${String(f.maxComplexity).padStart(2)} >100L=${f.oversizedFunctionCount}`
  );
}
console.log("");
console.log(`Cross-domain coupling check:   ${crossDomainCouplingViolations === 0 ? "PASS (0 cross-domain references)" : `FAIL (${crossDomainCouplingViolations} violations)`}`);
console.log(`Hard architectural invariants: ${hardViolations.length === 0 ? "PASS (0 violations)" : `FAIL (${hardViolations.length} violations)`}`);
for (const v of hardViolations) {
  console.log(`  [FAIL] ${v.id} (${v.file}): ${v.detail}`);
}
console.log(`Static crash/safety risks:     ${crashRisks.length} found (P0=${summary.metrics.p0CrashRiskCount}, forceUnwraps=${forceUnwrapCount}, @uncheckedSendable=${uncheckedSendableCount})`);
for (const r of crashRisks) {
  console.log(`  [${r.severity}] ${r.id} (${r.file}): ${r.detail}`);
}
console.log(`Cohesion/size target debts:    ${cohesionDebts.length} item(s) (maxFileLines=${maxFileLines}, maxFuncLoc=${maxFuncLoc}, oversizedFns=${totalOversizedFunctions})`);

if (hardViolations.length > 0) {
  process.exit(1);
}
if (mode === "strict" && (crashRisks.length > 0 || cohesionDebts.length > 0)) {
  console.error("STRICT MODE FAILED: resolve all static crash risks and cohesion debts.");
  process.exit(1);
}
console.log(`PASS: architecture gate (${mode} mode)`);
