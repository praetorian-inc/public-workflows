#!/usr/bin/env bash
#
# Contract + config-generation checks for the Codex reviewer graphify MCP
# surface (LAB-8389). Greps codex-code.yml and executes the extracted config
# writer + simulated codex-action writeProxyConfig merge locally.
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WF="$REPO_ROOT/.github/workflows/codex-code.yml"
INSTALLER="$REPO_ROOT/.github/actions/stage-review-skills/install-graphify-mcp.sh"

PASS=0
FAIL=0
ok()  { printf '  PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAIL=$((FAIL + 1)); }

T="$(mktemp -d "${TMPDIR:-/tmp}/codex-graphify.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
trap 'T="${T:-}"; case "${T##*/}" in codex-graphify.?*) rm -rf -- "$T" ;; esac' EXIT

echo "codex-graphify-tools.test.sh"

if [ ! -f "$WF" ]; then
  echo "ERROR: missing $WF" >&2
  exit 1
fi

# Security invariants unchanged: read-only sandbox, drop-sudo, ENG-8649 session trace.
if grep -E -q '^[[:space:]]*sandbox: read-only[[:space:]]*$' "$WF" &&
   grep -E -q '^[[:space:]]*safety-strategy: drop-sudo[[:space:]]*$' "$WF"; then
  ok "sandbox: read-only and safety-strategy: drop-sudo preserved"
else
  bad "sandbox: read-only and safety-strategy: drop-sudo preserved" "missing sandbox or safety-strategy lock"
fi

if grep -F -q -- '- name: Stage Codex session trace' "$WF" &&
   grep -F -q -- '- name: Upload Codex session trace' "$WF"; then
  ok "ENG-8649 Codex session trace staging/upload preserved"
else
  bad "ENG-8649 Codex session trace staging/upload preserved" "missing Stage/Upload Codex session trace steps"
fi

if grep -F -q '.mcp.json' "$WF"; then
  ok "purge removes PR-supplied .mcp.json"
else
  bad "purge removes PR-supplied .mcp.json" "missing .mcp.json in purge"
fi

# Shared installer wired in _pw window before Remove stage-script checkout.
if awk '
  /- name: Install graphify MCP server \(pinned, fail-open\)/ { in_step=1; step=NR; next }
  /- name: Remove stage-script checkout/ { remove=NR; in_step=0 }
  in_step && /- name: / { in_step=0 }
  in_step && /_pw\/\.github\/actions\/stage-review-skills\/install-graphify-mcp\.sh/ { saw_script=1 }
  in_step && /CHECKOUT_OK/ { saw_ok=1 }
  in_step && /rm -rf graphify-out/ { saw_rm=1 }
  END { exit(step && remove && step < remove && saw_script && saw_ok && saw_rm ? 0 : 1) }
' "$WF"; then
  ok "installs graphify MCP server via shared _pw installer (fail-open)"
else
  bad "installs graphify MCP server via shared _pw installer (fail-open)" "missing shared installer wiring or rm -rf graphify-out before Remove stage-script checkout"
fi

# FORMAT=querylog replaces FORMAT=codex completely.
# shellcheck disable=SC2016  # literal workflow text
if grep -F -q 'REQUIRED=true FORMAT=querylog QUERY_LOG="$RUNNER_TEMP/graphify-queries.jsonl"' "$WF" &&
   ! grep -F -q 'FORMAT=codex' "$WF"; then
  ok "Require graphify use uses FORMAT=querylog and drops FORMAT=codex"
else
  bad "Require graphify use uses FORMAT=querylog and drops FORMAT=codex" "FORMAT=querylog missing or FORMAT=codex still present"
fi

# Config + query log reset step runs before Run Codex.
if awk '
  /- name: Configure graphify MCP server and reset query log/ { cfg=NR }
  /- name: Run Codex/ { run=NR }
  END { exit(cfg && run && cfg < run ? 0 : 1) }
' "$WF"; then
  ok "MCP config and query log reset runs before Run Codex"
else
  bad "MCP config and query log reset runs before Run Codex" "config step missing or ordered after Run Codex"
fi

cfg_step="$(awk '/- name: Configure graphify MCP server and reset query log/ { on=1; print; next } on && /- name: / { exit } on { print }' "$WF")"
# shellcheck disable=SC2016  # literal workflow text
if grep -F -q 'rm -f -- "$GRAPHIFY_QUERY_LOG" "${HOME}/.codex/config.toml"' <<<"$cfg_step" &&
   grep -F -q 'python3 -I - "${HOME}/.codex/config.toml"' <<<"$cfg_step" &&
   grep -F -q '"-I",' <<<"$cfg_step" &&
   grep -F -q '"graphify.serve"' <<<"$cfg_step" &&
   grep -F -q '"$py" -I -c '\''import importlib.metadata' "$INSTALLER"; then
  ok "config writer resets log/config and isolates python (-I) + env (-i)"
else
  bad "config writer resets log/config and isolates python (-I) + env (-i)" "missing reset or isolation"
fi

# Extract and execute the real Python TOML writer, then apply codex-action's
# writeProxyConfig.ts prepend/append transformation and validate with tomllib.
printf '%s\n' "$cfg_step" | awk '
  /python3 -I - "\$\{HOME\}\/\.codex\/config\.toml"/ { on = 1; next }
  on && /^[[:space:]]*PY$/ { exit }
  on { sub(/^          /, ""); print }
' > "$T/write_cfg.py"

if [ ! -s "$T/write_cfg.py" ]; then
  bad "extracted Codex config writer is non-empty" "extraction produced empty file"
else
  ok "extracted Codex config writer is non-empty"
fi

if HOME='/tmp/fake home' GRAPHIFY_QUERY_LOG='/tmp/runner temp/graphify-queries.jsonl' \
   python3 -I "$T/write_cfg.py" "$T/config.toml" '/opt/venvs/graphifyy/bin/python' '/ws/dir "quoted"/graphify-out/graph.json' &&
   python3 -I - "$T/config.toml" <<'PY'
import sys, tomllib

raw = open(sys.argv[1], encoding="utf-8").read()
# Mirror openai/codex-action writeProxyConfig.ts: prepend root model_provider
# and append [model_providers.codex-action-responses-proxy].
merged = (
    'model_provider = "codex-action-responses-proxy"\n\n'
    + raw
    + '\n[model_providers.codex-action-responses-proxy]\n'
    + 'name = "codex-action-responses-proxy"\n'
    + 'base_url = "http://127.0.0.1:12345/v1"\n'
    + 'wire_api = "responses"\n'
)
data = tomllib.loads(merged)
assert data["model_provider"] == "codex-action-responses-proxy", data
assert data["model_providers"]["codex-action-responses-proxy"]["wire_api"] == "responses", data
g = data["mcp_servers"]["graphify"]
assert g["command"] == "/usr/bin/env", g
assert g["args"] == [
    "-i",
    "PATH=/usr/bin:/bin",
    "HOME=/tmp/fake home",
    "GRAPHIFY_QUERY_LOG=/tmp/runner temp/graphify-queries.jsonl",
    "GRAPHIFY_QUERY_LOG_ENABLE=1",
    "/opt/venvs/graphifyy/bin/python",
    "-I",
    "-m",
    "graphify.serve",
    '/ws/dir "quoted"/graphify-out/graph.json',
], g["args"]
assert g["enabled"] is True
assert g["startup_timeout_sec"] == 60
assert g["tool_timeout_sec"] == 60
assert g["enabled_tools"] == [
    "query_graph", "get_node", "get_neighbors", "get_community",
    "god_nodes", "graph_stats", "shortest_path",
], g["enabled_tools"]
assert g["disabled_tools"] == ["list_prs", "get_pr_impact", "triage_prs"], g["disabled_tools"]
PY
then
  ok "generated config.toml survives codex-action proxy prepend/append and passes tomllib"
else
  bad "generated config.toml survives codex-action proxy prepend/append and passes tomllib" "TOML parse or assertions failed"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
