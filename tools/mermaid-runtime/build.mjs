#!/usr/bin/env node
/**
 * Assembles the offline Mermaid.js + DOMPurify + hydration bootstrap bundle
 * for `core/crates/markdev-html/assets/mermaid-runtime.js`.
 *
 * Usage:
 *   node tools/mermaid-runtime/build.mjs [path-to-node_modules]
 */
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "../..");
const outPath = path.join(repoRoot, "core/crates/markdev-html/assets/mermaid-runtime.js");

const candidateNodeModules = [
  process.argv[2],
  path.join(__dirname, "node_modules"),
  path.join(repoRoot, "../GitPulse/node_modules"),
].filter(Boolean);

const nodeModulesDir = candidateNodeModules.find(
  (dir) =>
    existsSync(path.join(dir, "mermaid/dist/mermaid.min.js")) &&
    existsSync(path.join(dir, "dompurify/dist/purify.min.js")),
);

if (!nodeModulesDir) {
  console.error(
    "Could not locate mermaid/dist/mermaid.min.js and dompurify/dist/purify.min.js in:",
    candidateNodeModules,
  );
  process.exit(1);
}

const purifyJs = readFileSync(path.join(nodeModulesDir, "dompurify/dist/purify.min.js"), "utf8");
const mermaidJs = readFileSync(path.join(nodeModulesDir, "mermaid/dist/mermaid.min.js"), "utf8");
const bootstrapJs = readFileSync(path.join(__dirname, "bootstrap.js"), "utf8");

// Escape `</script` (case-insensitive) and `<!--` so the bundle is safe inside
// an inline `<script>...</script>` tag as well as a standalone `.js` asset.
function escapeForInlineScript(js) {
  return js
    .replace(/<\/(script)/gi, "<\\/$1")
    .replace(/<!--/g, "<\\!--");
}

const combined = [
  "/* MarkDev offline Mermaid + DOMPurify runtime (zero network calls) */",
  escapeForInlineScript(purifyJs.trim()),
  ";",
  escapeForInlineScript(mermaidJs.trim()),
  ";",
  escapeForInlineScript(bootstrapJs.trim()),
  "",
].join("\n");

if (/<\/script/i.test(combined)) {
  console.error("Refusing to write bundle: unescaped </script sequence remained.");
  process.exit(1);
}

mkdirSync(path.dirname(outPath), { recursive: true });
writeFileSync(outPath, combined, "utf8");
console.log(
  `Wrote ${outPath} (${(Buffer.byteLength(combined, "utf8") / (1024 * 1024)).toFixed(2)} MiB)`,
);
