"""Crawl the AWS CLI v2's own command tables into corpus/native/aws.json.

Why: withfig's aws spec drifts (2.36.1: 49 of 434 services missing, e.g.
bedrock-agentcore; s3api 12 of 117 operations; put-object 26 of 69
options). The CLI builds its commands from botocore's service models plus
its own customizations (s3 cp, ddb, wait, configure, ...), so loading those
tables offline — no API calls, no credentials — gives the real tree with
descriptions, without re-implementing the CLI's naming rules.

Run inside a venv with the pinned aws-cli source installed
(corpus/tools.json "aws"; scripts/crawl-native.sh does all of it):
  python crawl-aws.py <out.json.gz>      (~11 MB of JSON, ~1.3 MB gzipped)

Output: the corpus/native format of crawl-cobra.mjs, gzipped. Global options carry
"global": true, so the corpus-compiler adds them once, persistent.
"""

import gzip
import html
import json
import os
import re
import sys
from datetime import date

# Load the command tables only: never read the user's AWS config.
os.environ["AWS_CONFIG_FILE"] = os.devnull
os.environ["AWS_SHARED_CREDENTIALS_FILE"] = os.devnull
os.environ.pop("AWS_PROFILE", None)

import awscli  # noqa: E402
from awscli.clidriver import create_clidriver  # noqa: E402

MAX_DEPTH = 4
NO_VALUE_ACTIONS = ("store_true", "store_false")


def first_sentence(doc):
    """Plain-text first sentence of an HTML/RST doc string, <= 160 chars."""
    if not doc:
        return ""
    text = html.unescape(re.sub(r"<[^>]+>", " ", str(doc)))
    text = re.sub(r"[`*]", "", re.sub(r"\s+", " ", text)).strip()
    m = re.match(r"(.+?[.!?])(\s|$)", text)
    text = m.group(1) if m else text
    return text if len(text) <= 160 else text[:157].rstrip() + "..."


def takes_value(arg):
    action = getattr(arg, "_action", None) or getattr(arg, "action", None)
    if action in NO_VALUE_ACTIONS or getattr(arg, "cli_type_name", None) == "boolean":
        return False
    # nargs '?' = optional value (`--sse` alone is valid): it must not swallow
    # the next word, so it completes like a flag.
    return getattr(arg, "nargs", None) != "?"


def describe(cmd):
    try:
        if hasattr(cmd, "_operation_model"):
            return first_sentence(cmd._operation_model.documentation)
        if hasattr(cmd, "_get_service_model"):
            return first_sentence(cmd._get_service_model().documentation)
        return first_sentence(getattr(cmd, "DESCRIPTION", ""))
    except Exception:  # a model that fails to load keeps no description
        return ""


defs, def_ids, commands = [], {}, {}


def flag_ids(arg_table, is_global=False):
    ids = []
    for name, arg in arg_table.items():
        # Undocumented args stay: the CLI hides an operation's raw paging
        # options (--max-results, --next-token) from help but accepts them,
        # and aws_completer offers them.
        if getattr(arg, "positional_arg", False):
            continue
        d = {"names": ["--" + name], "description": first_sentence(getattr(arg, "documentation", "")),
             "takes_arg": takes_value(arg)}
        if is_global:
            d["global"] = True
        key = json.dumps(d, sort_keys=True)
        if key not in def_ids:
            def_ids[key] = len(defs)
            defs.append(d)
        ids.append(def_ids[key])
    return ids


def walk(path, table, depth):
    for name, cmd in table.items():
        if name == "help":
            continue
        p = path + [name]
        try:
            args = cmd.arg_table or {}
        except Exception:
            args = {}
        commands[" ".join(p)] = {"description": describe(cmd) or None, "flags": flag_ids(args)}
        if depth >= MAX_DEPTH:
            continue
        try:
            sub = cmd.subcommand_table or {}
        except Exception:
            sub = {}
        if sub:
            walk(p, sub, depth + 1)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: python crawl-aws.py <out.json.gz>")
    driver = create_clidriver()
    commands[""] = {"description": None, "flags": flag_ids(driver.arg_table, is_global=True)}
    walk([], driver.subcommand_table, 1)
    out = {"tool": "aws", "source": f"aws-cli {awscli.__version__} command tables (offline)",
           "crawled": date.today().isoformat(), "defs": defs, "commands": commands}
    data = (json.dumps(out, indent=1, ensure_ascii=False) + "\n").encode("utf-8")
    # mtime=0 and no stored filename: the same crawl gives identical bytes.
    with open(sys.argv[1], "wb") as f:
        f.write(gzip.compress(data, compresslevel=9, mtime=0))
    print(f"crawl-aws: {len(commands)} commands, {len(defs)} distinct flags", file=sys.stderr)


if __name__ == "__main__":
    main()
