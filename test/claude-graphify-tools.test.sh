#!/usr/bin/env bash
#
# Contract + config-generation checks for the Claude reviewer graphify MCP
# surface (LAB-8389). Greps claude-code.yml and executes the extracted inline
# JSON generator locally.
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WF="$REPO_ROOT/.github/workflows/claude-code.yml"
INSTALLER="$REPO_ROOT/.github/actions/stage-review-skills/install-graphify-mcp.sh"
# shellcheck source=test/graphify-mcp-test-helpers.sh
. "$REPO_ROOT/test/graphify-mcp-test-helpers.sh"

PASS=0
FAIL=0
ok()  { printf '  PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAIL=$((FAIL + 1)); }

T="$(mktemp -d "${TMPDIR:-/tmp}/claude-graphify.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
trap 'T="${T:-}"; case "${T##*/}" in claude-graphify.?*) rm -rf -- "$T" ;; esac' EXIT

echo "claude-graphify-tools.test.sh"

if [ ! -f "$WF" ]; then
  echo "ERROR: missing $WF" >&2
  exit 1
fi

ALLOWED_LINE="$(grep -E '^[[:space:]]*--allowedTools ' "$WF" | head -1 || true)"
DISALLOWED_LINE="$(grep -E '^[[:space:]]*--disallowedTools ' "$WF" | head -1 || true)"

if ! grep -F -q 'Bash(graphify' <<<"$ALLOWED_LINE"; then
  ok "allowedTools removes Bash(graphify ...)"
else
  bad "allowedTools removes Bash(graphify ...)" "allowed=$ALLOWED_LINE"
fi

for t in query_graph get_node get_neighbors get_community god_nodes graph_stats shortest_path; do
  if grep -F -q "mcp__graphify__${t}" <<<"$ALLOWED_LINE"; then
    ok "allowedTools permits mcp__graphify__${t}"
  else
    bad "allowedTools permits mcp__graphify__${t}" "missing in $ALLOWED_LINE"
  fi
done

for t in list_prs get_pr_impact triage_prs; do
  if grep -F -q "mcp__graphify__${t}" <<<"$DISALLOWED_LINE"; then
    ok "disallowedTools denies mcp__graphify__${t}"
  else
    bad "disallowedTools denies mcp__graphify__${t}" "missing in $DISALLOWED_LINE"
  fi
done

if grep -E -q '^[[:space:]]*--strict-mcp-config[[:space:]]*$' "$WF"; then
  ok "CLAUDE_HARDENED_ARGS includes --strict-mcp-config"
else
  bad "CLAUDE_HARDENED_ARGS includes --strict-mcp-config" "missing --strict-mcp-config"
fi

# Both primary and refusal-retry action steps pass the inline --mcp-config.
# shellcheck disable=SC2016  # literal workflow text
mcp_flag_count="$(grep -F -c -- "--mcp-config '\${{ steps.graphify-config.outputs.mcp_config }}'" "$WF" || true)"
if [ "$mcp_flag_count" -eq 2 ]; then
  ok "both primary and refusal-retry steps pass inline --mcp-config"
else
  bad "both primary and refusal-retry steps pass inline --mcp-config" "expected 2 occurrences, found $mcp_flag_count"
fi

if purge_step_has_literals "$WF" "-iname '.mcp.json'"; then
  ok "purge step removes PR-supplied .mcp.json"
else
  bad "purge step removes PR-supplied .mcp.json" "missing -iname '.mcp.json' inside Purge PR-supplied step"
fi

# Shared installer wired in _pw window before Remove stage-script checkout.
if workflow_wires_shared_installer "$WF"; then
  ok "installs graphify MCP server via shared _pw installer (fail-open)"
else
  bad "installs graphify MCP server via shared _pw installer (fail-open)" "missing shared installer wiring or rm -rf graphify-out before Remove stage-script checkout"
fi

if workflow_uses_args_json "$WF"; then
  ok "wires GRAPHIFY_ARGS_JSON from steps.graphify-mcp.outputs.args_json (not outputs.python)"
else
  bad "wires GRAPHIFY_ARGS_JSON from steps.graphify-mcp.outputs.args_json (not outputs.python)" "missing GRAPHIFY_ARGS_JSON wiring or legacy outputs.python remains"
fi

# GRAPHIFY_QUERY_LOG is no longer leaked into GITHUB_ENV (passes only via env -i to graphify.serve).
if ! grep -F -q 'echo "GRAPHIFY_QUERY_LOG=' "$WF" &&
   ! grep -F -q 'echo "GRAPHIFY_QUERY_LOG_ENABLE=' "$WF"; then
  ok "GRAPHIFY_QUERY_LOG is not exported into GITHUB_ENV"
else
  bad "GRAPHIFY_QUERY_LOG is not exported into GITHUB_ENV" "found GITHUB_ENV export for GRAPHIFY_QUERY_LOG*"
fi

cfg_step="$(awk '/- name: Configure graphify MCP server and reset query log/ { on=1; print; next } on && /- name: / { exit } on { print }' "$WF")"
# shellcheck disable=SC2016  # literal workflow text
if grep -F -q 'python3 -I - "$GRAPHIFY_ARGS_JSON"' <<<"$cfg_step" &&
   config_step_consumes_args_json "$cfg_step" "$INSTALLER"; then
  ok "MCP config consumes GRAPHIFY_ARGS_JSON via python3 -I and /usr/bin/env without inline argv"
else
  bad "MCP config consumes GRAPHIFY_ARGS_JSON via python3 -I and /usr/bin/env without inline argv" "missing json.loads/isolation or inline argv remains"
fi

# Extract and run the real Python MCP config generator.
printf '%s\n' "$cfg_step" | awk '
  /python3 -I - "\$GRAPHIFY_ARGS_JSON"/ { on = 1; next }
  on && /^[[:space:]]*PY$/ { exit }
  on { sub(/^          /, ""); print }
' > "$T/gen_mcp.py"

if [ ! -s "$T/gen_mcp.py" ]; then
  bad "extracted Claude MCP JSON generator is non-empty" "extraction produced empty file"
else
  ok "extracted Claude MCP JSON generator is non-empty"
fi

graph_path="$T/o'reilly/dir \"quoted\"/graphify-out/graph.json"
mkdir -p -- "$(dirname -- "$graph_path")"
printf '{"nodes":[]}\n' > "$graph_path"
synth_args="$(synthetic_graphify_args_json "$graph_path")"

out_present="$(python3 -I "$T/gen_mcp.py" "$synth_args" "$graph_path")"
out_missing="$(python3 -I "$T/gen_mcp.py" "$synth_args" "$T/absent.json")"
out_noargs="$(python3 -I "$T/gen_mcp.py" "" "$graph_path")"

if python3 -I - "$out_present" "$out_missing" "$out_noargs" "$synth_args" "$graph_path" <<'PY'
import json, shlex, sys

present, missing, noargs, expected_args_raw, graph = sys.argv[1:6]
expected_args = json.loads(expected_args_raw)
assert "\n" not in present, "must be single line"
assert "'" not in present, "must escape single quotes for single-quoted claude_args"
# Simulate single-quoted --mcp-config '<value>' parsing.
toks = shlex.split("--mcp-config '" + present + "' --strict-mcp-config")
assert toks[0] == "--mcp-config" and toks[2] == "--strict-mcp-config", toks
cfg = json.loads(toks[1])
g = cfg["mcpServers"]["graphify"]
assert g["command"] == "/usr/bin/env", g
assert g["args"] == expected_args, (g["args"], expected_args)
assert g["args"][-1] == graph, g["args"][-1]
assert "o'home dir" in g["args"][2], g["args"][2]
assert 'dir "quoted"' in g["args"][-1] and "o'reilly" in g["args"][-1], g["args"][-1]
assert missing == '{"mcpServers":{}}', missing
assert noargs == '{"mcpServers":{}}', noargs
PY
then
  ok "extracted MCP JSON generator round-trips spaces, single quotes, and double quotes cleanly"
else
  bad "extracted MCP JSON generator round-trips spaces, single quotes, and double quotes cleanly" "present=[$out_present] missing=[$out_missing] noargs=[$out_noargs]"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
