// Combine the extractor's embed/ + extras/ JSON files into one
// key -> spec JSON object for the Zig corpus-compiler.
// Usage: node combine.mjs <extracted-dir> <out-bundle.json>
import fs from "node:fs";
import path from "node:path";

const [dir, out] = process.argv.slice(2);
if (!dir || !out) {
  console.error("usage: node combine.mjs <extracted-dir> <out-bundle.json>");
  process.exit(2);
}
const index = JSON.parse(fs.readFileSync(path.join(dir, "index.json"), "utf8"));
const bundle = {};
const missing = [];
for (const entry of index.entries) {
  const name = entry.name;
  const candidates = [
    path.join(dir, "embed", name + ".json"),
    path.join(dir, "extras", name + ".json"),
  ];
  const file = candidates.find((p) => fs.existsSync(p));
  if (!file) {
    missing.push(name);
    continue;
  }
  bundle[name] = JSON.parse(fs.readFileSync(file, "utf8"));
}
if (missing.length > 0) {
  console.error(`missing extracted specs for: ${missing.slice(0, 10).join(", ")}`);
  process.exit(1);
}
fs.writeFileSync(out, JSON.stringify(bundle));
console.log(`combined ${Object.keys(bundle).length} specs from ${idxVersion(index)} -> ${out}`);

function idxVersion(i) {
  return i.stats ? `${i.stats.total} extracted` : "source";
}
