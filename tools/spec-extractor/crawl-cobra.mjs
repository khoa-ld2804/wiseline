// Crawl a Cobra CLI's own completion (`<cmd> __complete ...`): every
// subcommand and every flag it really has, with descriptions.
//
// Why: withfig specs are hand-written and drift — kubectl's has no
// --context/--cluster/--kubeconfig at all. Cobra CLIs list their real tree,
// so the corpus-compiler merges in whatever the spec is missing. Output is
// committed under corpus/native/, so corpus builds never need these CLIs
// installed; re-crawl when a CLI gains commands or flags.
//
// Usage: node crawl-cobra.mjs <out-dir> <cmd>...
//   <cmd>: ONLY known Cobra CLIs (kubectl helm gh docker podman ...) —
//          `__complete` is passed as an argument, which a non-Cobra tool
//          would treat as a real one.
//
// Safety: every call runs with an empty KUBECONFIG, empty config dirs, no
// tokens and an unreachable proxy, so dynamic completions fail fast instead
// of reaching clusters, registries or APIs with the user's credentials.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const [outDir, ...cmds] = process.argv.slice(2);
if (!outDir || cmds.length === 0) {
  console.error("usage: node crawl-cobra.mjs <out-dir> <cmd>...");
  process.exit(2);
}

const MAX_DEPTH = 4;
const sandbox = fs.mkdtempSync(path.join(os.tmpdir(), "crawl-cobra-"));
const emptyFile = path.join(sandbox, "empty");
fs.writeFileSync(emptyFile, "");
const dead = "http://127.0.0.1:1";
const env = {
  ...process.env,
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
};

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

function crawl(cmd) {
  const defs = [];
  const defId = new Map();
  const commands = {};
  const queue = [{ p: [], description: null }];
  while (queue.length > 0) {
    const { p, description } = queue.shift();
    const helpText = run(cmd, [...p, "--help"]) ?? "";
    if (p.length > 0 && !isCommand(helpText, cmd, p)) continue;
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

fs.mkdirSync(outDir, { recursive: true });
for (const cmd of cmds) {
  if (complete(cmd, [""]) === null) {
    console.error(`crawl-cobra: ${cmd}: not installed or not a Cobra CLI, skipped`);
    continue;
  }
  const { defs, commands } = crawl(cmd);
  const out = { tool: cmd, source: "cobra __complete", crawled: new Date().toISOString().slice(0, 10), defs, commands };
  fs.writeFileSync(path.join(outDir, cmd + ".json"), JSON.stringify(out, null, 1) + "\n");
  console.error(`crawl-cobra: ${cmd}: ${Object.keys(commands).length} commands, ${defs.length} distinct flags`);
}
fs.rmSync(sandbox, { recursive: true, force: true });
