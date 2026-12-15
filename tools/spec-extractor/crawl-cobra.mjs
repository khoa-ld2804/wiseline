// Crawl a Cobra CLI's own completion (`<cmd> __complete ...`): every
// subcommand and every flag it really has, with descriptions.
//
// Why: withfig specs are hand-written and drift — kubectl's has no
// --context/--cluster/--kubeconfig at all. Cobra CLIs list their real tree,
// so the corpus-compiler merges in whatever the spec is missing. Output is
// committed under corpus/native/, so corpus builds never need these CLIs
// installed; re-crawl when a CLI gains commands or flags.
//
// Usage:
//   node crawl-cobra.mjs <out-dir> --manifest corpus/tools.json [tool...]
//     the reproducible path: downloads the pinned official binaries for this
//     OS/CPU, checks their sha256, crawls them (default: every tool listed)
//   node crawl-cobra.mjs <out-dir> <cmd>... [--as NAME] [--minus FILE]
//     crawls CLIs installed on this machine. --as names the output file;
//     --minus drops every command FILE already has — e.g. Docker Desktop's
//     extra plugins: docker --as docker-desktop --minus corpus/native/docker.json
//   Only known Cobra CLIs: `__complete` is passed as an argument, which a
//   non-Cobra tool would treat as a real one.
//
// Safety: every call runs with an empty KUBECONFIG, empty config dirs, no
// tokens and an unreachable proxy, so dynamic completions fail fast instead
// of reaching clusters, registries or APIs with the user's credentials.
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const argv = process.argv.slice(2);
const outDir = argv.shift();
let manifestPath = null;
let asName = null;
let minusPath = null;
const cmds = [];
while (argv.length > 0) {
  const a = argv.shift();
  if (a === "--manifest") manifestPath = argv.shift();
  else if (a === "--as") asName = argv.shift();
  else if (a === "--minus") minusPath = argv.shift();
  else cmds.push(a);
}
if (!outDir || (!manifestPath && cmds.length === 0) || (asName && cmds.length !== 1)) {
  console.error("usage: node crawl-cobra.mjs <out-dir> --manifest <tools.json> [tool...]");
  console.error("       node crawl-cobra.mjs <out-dir> <cmd>... [--as NAME] [--minus FILE]");
  process.exit(2);
}

const MAX_DEPTH = 4;
const sandbox = fs.mkdtempSync(path.join(os.tmpdir(), "crawl-cobra-"));
const emptyFile = path.join(sandbox, "empty");
fs.writeFileSync(emptyFile, "");
const dead = "http://127.0.0.1:1";
const env = { ...process.env };
// KEY (Windows): names are case-insensitive, and Git Bash hands children
// upper-case copies (PROGRAMFILES): setting `ProgramFiles` beside it left the
// real value for docker to read. Replace every case-variant of a name.
function setEnv(name, value) {
  for (const k of Object.keys(env)) if (k.toLowerCase() === name.toLowerCase()) delete env[k];
  env[name] = value;
}
for (const [k, v] of Object.entries({
  KUBECONFIG: emptyFile,
  DOCKER_HOST: "tcp://127.0.0.1:1",
  CONTAINER_HOST: "tcp://127.0.0.1:1",
  DOCKER_CONFIG: sandbox,
  GH_CONFIG_DIR: sandbox,
  GH_TOKEN: "",
  GITHUB_TOKEN: "",
  HELM_CONFIG_HOME: sandbox,
  HELM_CACHE_HOME: sandbox,
  HELM_DATA_HOME: sandbox,
  AWS_CONFIG_FILE: emptyFile,
  AWS_SHARED_CREDENTIALS_FILE: emptyFile,
  HTTP_PROXY: dead,
  HTTPS_PROXY: dead,
  NO_PROXY: "",
})) setEnv(k, v);

function run(cmd, args) {
  const r = spawnSync(cmd, args, { env, encoding: "utf8", timeout: 15000, windowsHide: true });
  return r.error || typeof r.stdout !== "string" ? null : r.stdout;
}

/** One `__complete` call → [{ name, description }], or null when not Cobra. */
function complete(cmd, args) {
  const out = run(cmd, ["__complete", ...args]);
  if (out === null) return null;
  const lines = out.split(/\r?\n/).filter((l) => l.length > 0);
  // Cobra always ends with the ShellCompDirective line, `:<n>`.
  if (lines.length === 0 || !/^:\d+$/.test(lines[lines.length - 1])) return null;
  return lines.slice(0, -1).map((l) => {
    const tab = l.indexOf("\t");
    return tab < 0 ? { name: l, description: "" } : { name: l.slice(0, tab), description: l.slice(tab + 1) };
  });
}

const escapeRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** Does `long` take a value? From the help text: pflag prints a value
 *  name after value flags (`--output string   desc`) and none after
 *  booleans (`--all   desc`); kubectl prints defaults (`--all=false:`).
 *  null when the flag isn't in this help (kubectl hides globals). */
function helpTakesArg(text, long) {
  const tails = String.raw`(=[^:\s]*:|\[=[^\]]*\]| [^\s-]\S*(?=\s{2,}|$)|(?=\s{2,}|$))`;
  const m = text.match(new RegExp(String.raw`(?:^|[\s,])` + escapeRe(long) + tails, "m"));
  if (!m) return null;
  const tail = m[1];
  if (tail.startsWith("=")) return !/^=(false|true):$/.test(tail);
  // `[=x]` (bare or after the value name) = optional value: `--dry-run`
  // alone is valid, so it must not swallow the next word.
  return tail.startsWith(" ") && !tail.includes("[=");
}

/** A completion candidate is a real subcommand only when its own help's
 *  usage line starts with the full path: argument values print the
 *  parent's help (whose examples may still mention them, so only the
 *  usage line counts). Forms: `Usage:\n  kubectl get`, `USAGE\n  gh pr`,
 *  `Usage:  docker container ls`. */
function isCommand(helpText, cmd, p) {
  const m = helpText.match(/^usage:?[ \t]*(\S.*)?\r?\n(?:[ \t]*\r?\n)*[ \t]*(.*)$/im);
  if (!m) return false;
  const usage = (m[1] ?? m[2]).trim();
  return new RegExp("^" + escapeRe([cmd, ...p].join(" ")) + String.raw`(\s|\[|$)`).test(usage);
}

/** Cobra prints a shorthand and its long form with the same usage text:
 *  group by description to rebuild ["-n", "--namespace"]. Only a group
 *  with exactly one long name is a pair; distinct flags that merely share
 *  a description stay separate. */
function flagGroups(flags) {
  const groups = new Map();
  for (const f of flags) {
    if (!f.name.startsWith("-")) continue;
    const g = groups.get(f.description) ?? [];
    g.push(f.name);
    groups.set(f.description, g);
  }
  const out = [];
  for (const [description, names] of groups) {
    const longs = names.filter((n) => n.startsWith("--"));
    if (longs.length === 1) out.push({ description, names: [...names.filter((n) => !n.startsWith("--")), longs[0]] });
    else for (const n of names) out.push({ description, names: [n] });
  }
  return out;
}

// `tool` is the command name the CLI prints in its usage lines; `cmd` is
// what to run (a name on PATH, or a downloaded binary's path).
function crawl(tool, cmd) {
  const defs = [];
  const defId = new Map();
  const commands = {};
  const queue = [{ p: [], description: null }];
  while (queue.length > 0) {
    const { p, description } = queue.shift();
    const helpText = run(cmd, [...p, "--help"]) ?? "";
    if (p.length > 0 && !isCommand(helpText, tool, p)) continue;
    const ids = [];
    for (const g of flagGroups(complete(cmd, [...p, "-"]) ?? [])) {
      const key = g.names.join(" ");
      if (!defId.has(key)) {
        const long = g.names[g.names.length - 1];
        let takesArg = helpTakesArg(helpText, long);
        if (takesArg === null) {
          // Fallback: a boolean flag leaves positional completion unchanged.
          const after = complete(cmd, [...p, long, ""]);
          const plain = complete(cmd, [...p, ""]);
          takesArg = JSON.stringify(after) !== JSON.stringify(plain);
        }
        defId.set(key, defs.length);
        defs.push({ names: g.names, description: g.description, takes_arg: takesArg });
      }
      ids.push(defId.get(key));
    }
    commands[p.join(" ")] = { description, flags: ids };
    if (p.length >= MAX_DEPTH) continue;
    for (const s of complete(cmd, [...p, ""]) ?? []) {
      // `help <cmd>` only re-lists commands; flags/values are not commands.
      if (s.name === "help" || !/^[A-Za-z0-9][\w.:-]*$/.test(s.name)) continue;
      queue.push({ p: [...p, s.name], description: s.description || null });
    }
  }
  return { defs, commands };
}

// ---- pinned binaries (--manifest) ----------------------------------------

const exe = process.platform === "win32" ? ".exe" : "";
const platform = `${{ win32: "windows", darwin: "macos" }[process.platform] ?? process.platform}-${process.arch === "x64" ? "amd64" : process.arch}`;
// KEY (Windows): Git Bash's GNU tar reads `C:` as a remote host and cannot
// open zips; the bsdtar Windows ships opens both.
const tarBin = process.platform === "win32" ? path.join(process.env.SystemRoot ?? "C:\\Windows", "System32", "tar.exe") : "tar";

/** Downloads one pinned file, checks its sha256, returns the path of the
 *  binary in it (extracted when `bin` names a path inside an archive). */
async function fetchPinned(name, entry) {
  const res = await fetch(entry.url);
  if (!res.ok) throw new Error(`${name}: HTTP ${res.status} for ${entry.url}`);
  const data = Buffer.from(await res.arrayBuffer());
  const sum = crypto.createHash("sha256").update(data).digest("hex");
  if (sum !== entry.sha256) throw new Error(`${name}: sha256 mismatch for ${entry.url} (got ${sum})`);
  const dir = fs.mkdtempSync(path.join(sandbox, `dl-${name}-`));
  const file = path.join(dir, path.basename(new URL(entry.url).pathname));
  fs.writeFileSync(file, data);
  if (!entry.bin) return file;
  const r = spawnSync(tarBin, ["-xf", path.basename(file)], { cwd: dir, encoding: "utf8" });
  if (r.status !== 0) throw new Error(`${name}: extracting ${file}: ${r.stderr || r.error}`);
  return path.join(dir, entry.bin);
}

/** Installs a tool's pinned binary (and docker CLI plugins) in the sandbox;
 *  returns the binary path. */
async function installPinned(tool, spec) {
  const entry = spec[platform];
  if (!entry) throw new Error(`${tool}: no pinned binary for ${platform}`);
  const binDir = path.join(sandbox, "bin");
  fs.mkdirSync(binDir, { recursive: true });
  // Named like the real command: some CLIs print argv[0] in their usage lines.
  const dest = path.join(binDir, tool + exe);
  fs.copyFileSync(await fetchPinned(tool, entry), dest);
  fs.chmodSync(dest, 0o755);
  for (const [plugin, pspec] of Object.entries(spec.plugins ?? {})) {
    const pentry = pspec[platform];
    if (!pentry) throw new Error(`${tool} plugin ${plugin}: no pinned binary for ${platform}`);
    // docker looks in $DOCKER_CONFIG/cli-plugins (DOCKER_CONFIG = sandbox).
    const pdir = path.join(sandbox, "cli-plugins");
    fs.mkdirSync(pdir, { recursive: true });
    const pdest = path.join(pdir, `${tool}-${plugin}${exe}`);
    fs.copyFileSync(await fetchPinned(`${tool}-${plugin}`, pentry), pdest);
    fs.chmodSync(pdest, 0o755);
  }
  return dest;
}

/** Drops the commands another crawl already has, and flags left unused. */
function minus(result, otherPath) {
  const other = JSON.parse(fs.readFileSync(otherPath, "utf8"));
  const commands = {};
  for (const [p, c] of Object.entries(result.commands)) if (!(p in other.commands)) commands[p] = c;
  const remap = new Map();
  const defs = [];
  for (const c of Object.values(commands)) {
    c.flags = c.flags.map((id) => {
      if (!remap.has(id)) remap.set(id, defs.push(result.defs[id]) - 1);
      return remap.get(id);
    });
  }
  return { defs, commands };
}

// ---- main ----------------------------------------------------------------

const jobs = []; // { tool, cmd, name, source }
if (manifestPath) {
  // KEY: docker also loads CLI plugins from system dirs (docker/cli
  // cli-plugins/manager): on Windows from %ProgramData%/%ProgramFiles%
  // \Docker\cli-plugins — Docker Desktop's ai/desktop/model/... leaked into
  // the "pinned" crawl — so point both into the sandbox; on Unix they are
  // fixed paths, so refuse to crawl over a populated one.
  // KEY: only `__complete` and `--help` ever run, which never execute a
  // command's action. But a CLI that hands arguments through to plugins
  // (kubectl finds kubectl-* on PATH) would hand `--help` to whatever
  // binary sits there: give the pinned binaries a PATH with nothing on it.
  setEnv("PATH", process.platform === "win32"
    ? [path.join(sandbox, "bin"), path.join(process.env.SystemRoot ?? "C:\\Windows", "System32")].join(path.delimiter)
    : [path.join(sandbox, "bin"), "/usr/bin", "/bin"].join(path.delimiter));
  // Windows resets a 64-bit child's ProgramFiles from ProgramW6432.
  setEnv("ProgramData", path.join(sandbox, "programdata"));
  setEnv("ProgramFiles", path.join(sandbox, "programfiles"));
  setEnv("ProgramW6432", path.join(sandbox, "programfiles"));
  const unixPluginDirs = ["/usr/local/lib/docker/cli-plugins", "/usr/local/libexec/docker/cli-plugins", "/usr/lib/docker/cli-plugins", "/usr/libexec/docker/cli-plugins"];
  const leaking = process.platform === "win32" ? [] : unixPluginDirs.filter((d) => fs.existsSync(d) && fs.readdirSync(d).length > 0);
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  // Entries with a `kind` (aws: "awscli-source") have their own crawler.
  const tools = cmds.length > 0 ? cmds : Object.keys(manifest).filter((k) => !k.startsWith("_") && !manifest[k].kind);
  for (const tool of tools) {
    if (!manifest[tool]) throw new Error(`${tool}: not in ${manifestPath}`);
    if (manifest[tool].plugins && leaking.length > 0) {
      throw new Error(`${tool}: host plugins in ${leaking.join(", ")} would leak into the pinned crawl; crawl on a machine without them`);
    }
    const version = manifest[tool].version;
    jobs.push({ tool, cmd: await installPinned(tool, manifest[tool]), name: tool, source: `cobra __complete, pinned ${tool} ${version} (${platform})` });
  }
} else {
  for (const cmd of cmds) jobs.push({ tool: cmd, cmd, name: asName ?? cmd, source: "cobra __complete, installed binary" });
}

fs.mkdirSync(outDir, { recursive: true });
for (const { tool, cmd, name, source } of jobs) {
  if (complete(cmd, [""]) === null) {
    console.error(`crawl-cobra: ${tool}: not installed or not a Cobra CLI, skipped`);
    continue;
  }
  let result = crawl(tool, cmd);
  if (minusPath) result = minus(result, minusPath);
  const out = { tool, source, crawled: new Date().toISOString().slice(0, 10), defs: result.defs, commands: result.commands };
  fs.writeFileSync(path.join(outDir, name + ".json"), JSON.stringify(out, null, 1) + "\n");
  console.error(`crawl-cobra: ${name}: ${Object.keys(result.commands).length} commands, ${result.defs.length} distinct flags`);
}
fs.rmSync(sandbox, { recursive: true, force: true });
