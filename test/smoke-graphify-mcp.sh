#!/usr/bin/env bash
#
# Live end-to-end smoke test for the shared graphify MCP server stack (LAB-8389):
#   1. Runs the real install-graphify-mcp.sh into an isolated PIPX_HOME with a
#      space in RUNNER_TEMP (proving F7 --pip-args quoting live) and a PR-planted
#      json.py decoy in the workspace (proving python -I / PYTHONSAFEPATH live).
#   2. Spawns the exact /usr/bin/env + args_json command over stdio MCP with a
#      canary secret in the parent env, executes initialize -> tools/list (exact
#      10-tool surface assertion, written to $T/live-tools.json) ->
#      tools/call(query_graph), and exits cleanly.
#   3. Runs the real check-graphify-use.sh (FORMAT=querylog) against the query
#      log emitted by graphify.serve and verifies confirmation.
#   4. Installs the pinned @google/gemini-cli-core from gemini-code.yml into an
#      isolated npm prefix and validates the real extracted SETTINGS_EOF +
#      settings injector + ci-review-deny.toml against PolicyEngine, isEnabled,
#      and generateValidName over the live tool surface (G2 / G9).
#   5. Installs the pinned @openai/codex from codex-code.yml into an isolated
#      npm prefix, runs `codex mcp get graphify --json` against the real
#      extracted config.toml + writeProxyConfig merge, and verifies invalid
#      default_tools_approval_mode is rejected (G9 / C1).
#
# Requires network access (PyPI via pipx, npm registry), pipx, python3, node, npm.
# Never mutates ~/.local/pipx or global npm.
#
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
INSTALLER="$REPO_ROOT/.github/actions/stage-review-skills/install-graphify-mcp.sh"
CHECKER="$REPO_ROOT/.github/actions/stage-review-skills/check-graphify-use.sh"
GEMINI_WF="$REPO_ROOT/.github/workflows/gemini-code.yml"
CODEX_WF="$REPO_ROOT/.github/workflows/codex-code.yml"
# shellcheck source=test/graphify-mcp-test-helpers.sh
. "$REPO_ROOT/test/graphify-mcp-test-helpers.sh"

for cmd in pipx python3 node npm; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found on PATH: $cmd" >&2
    exit 1
  fi
done

for f in "$INSTALLER" "$CHECKER" "$GEMINI_WF" "$CODEX_WF"; do
  if [ ! -f "$f" ]; then
    echo "ERROR: missing required file: $f" >&2
    exit 1
  fi
done

T="$(mktemp -d "${TMPDIR:-/tmp}/smoke-graphify-mcp.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
T="$(cd -- "$T" && pwd -P)"
trap 'T="${T:-}"; case "${T##*/}" in smoke-graphify-mcp.?*) rm -rf -- "$T" ;; esac' EXIT

rt="$T/runner temp"
ws="$T/ws"
out="$T/out"
live_tools="$T/live-tools.json"
mkdir -p -- "$T/pipx" "$T/pipx-bin" "$rt" "$ws/graphify-out"
: > "$out"

# Minimal valid graphify graph + PR-planted json.py decoy to prove python -I isolation.
cat > "$ws/graphify-out/graph.json" <<'JSON'
{"directed":true,"nodes":[{"id":"n1","label":"Hello","source_file":"hello.go","community":0}],"links":[]}
JSON

cat > "$ws/json.py" <<'PY'
raise SystemExit("PR-planted json.py hijacked python")
PY

echo "smoke-graphify-mcp.sh"

# 1. Install pinned graphifyy[mcp] + mcp constraint into isolated PIPX_HOME.
# Default PIPX_DEFAULT_PYTHON to PATH python3 (3.12 on ubuntu-24.04 and local
# Python 3.12 setups) so Homebrew pipx pinned to 3.14 does not try to compile
# cryptography from source on macOS; callers can still override PIPX_DEFAULT_PYTHON.
(
  unset PIPX_LOCAL_VENVS PIPX_SHARED_LIBS PIPX_MAN_DIR
  cd -- "$ws"
  PIPX_HOME="$T/pipx" \
    PIPX_BIN_DIR="$T/pipx-bin" \
    PIPX_DEFAULT_PYTHON="${PIPX_DEFAULT_PYTHON:-$(command -v python3)}" \
    GITHUB_WORKSPACE="$ws" \
    RUNNER_TEMP="$rt" \
    GITHUB_OUTPUT="$out" \
    bash "$INSTALLER"
)

args_json="$(awk '/^args_json=/ { sub(/^args_json=/, ""); print; exit }' "$out")"
if [ -z "$args_json" ]; then
  echo "FAIL: install-graphify-mcp.sh did not emit non-empty args_json in $out" >&2
  exit 1
fi
echo "  PASS  install-graphify-mcp.sh installed into isolated PIPX_HOME and emitted args_json (with space in RUNNER_TEMP)"

# 2. Spawn /usr/bin/env + args_json over MCP stdio and exercise the full handshake.
(
  cd -- "$ws"
  python3 -I - "$args_json" "$ws" "$T/pipx" "$live_tools" <<'PY'
import json
import os
import select
import subprocess
import sys
import time

args_raw, ws, pipx_home, live_tools_path = sys.argv[1:5]
argv = json.loads(args_raw)
if not isinstance(argv, list) or not argv or argv[0] != "-i":
    raise SystemExit(f"FAIL: expected argv starting with '-i', got: {argv!r}")
real_pipx = os.path.realpath(pipx_home)
if not any(
    os.path.isabs(str(a))
    and os.path.realpath(os.path.dirname(str(a))).startswith(real_pipx + os.sep)
    for a in argv
):
    raise SystemExit(f"FAIL: expected isolated venv python under {real_pipx}, got: {argv!r}")
if any("CANARY_SECRET" in str(a) for a in argv):
    raise SystemExit("FAIL: CANARY_SECRET unexpectedly present in args_json")

EXPECTED_TOOLS = {
    "query_graph",
    "get_node",
    "get_neighbors",
    "get_community",
    "god_nodes",
    "graph_stats",
    "shortest_path",
    "list_prs",
    "get_pr_impact",
    "triage_prs",
}

TIMEOUT_SEC = 30.0
deadline = time.monotonic() + TIMEOUT_SEC
child_env = dict(os.environ, CANARY_SECRET="should-not-leak")

proc = subprocess.Popen(
    ["/usr/bin/env", *argv],
    cwd=ws,
    env=child_env,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None

stdout_fd = proc.stdout.fileno()
stderr_fd = proc.stderr.fileno()
stdout_buf = bytearray()
stderr_buf = bytearray()
pending_lines: list[bytes] = []


def send(payload: dict) -> None:
    data = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
    proc.stdin.write(data)
    proc.stdin.flush()


def read_response(expected_id: int) -> dict:
    open_fds = [stdout_fd, stderr_fd]
    while True:
        while pending_lines:
            raw_line = pending_lines.pop(0).strip()
            if not raw_line:
                continue
            msg = json.loads(raw_line.decode("utf-8"))
            if "id" not in msg or msg["id"] is None:
                # Server-initiated notification; keep reading.
                continue
            if msg["id"] != expected_id:
                raise SystemExit(
                    f"FAIL: expected JSON-RPC id={expected_id}, got {msg!r}"
                )
            if "error" in msg:
                raise SystemExit(
                    f"FAIL: JSON-RPC error for id={expected_id}: {msg['error']!r}\n"
                    f"stderr: {stderr_buf.decode('utf-8', errors='replace')}"
                )
            return msg

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise SystemExit(
                f"FAIL: timed out after {TIMEOUT_SEC}s waiting for id={expected_id}\n"
                f"stderr: {stderr_buf.decode('utf-8', errors='replace')}"
            )

        readable, _, _ = select.select(open_fds, [], [], remaining)
        if not readable:
            continue
        for fd in readable:
            chunk = os.read(fd, 65536)
            if fd == stderr_fd:
                if chunk:
                    stderr_buf.extend(chunk)
                else:
                    open_fds.remove(stderr_fd)
            else:
                if not chunk:
                    raise SystemExit(
                        f"FAIL: MCP server closed stdout before id={expected_id} "
                        f"(rc={proc.poll()})\n"
                        f"stderr: {stderr_buf.decode('utf-8', errors='replace')}"
                    )
                stdout_buf.extend(chunk)
                while True:
                    nl = stdout_buf.find(b"\n")
                    if nl == -1:
                        break
                    pending_lines.append(bytes(stdout_buf[:nl]))
                    del stdout_buf[: nl + 1]


try:
    # Step 2a: initialize
    send({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "smoke", "version": "1.0"},
        },
    })
    init_resp = read_response(1)
    server_name = init_resp.get("result", {}).get("serverInfo", {}).get("name")
    if server_name != "graphify":
        raise SystemExit(f"FAIL: expected serverInfo.name=='graphify', got: {init_resp!r}")

    # On Linux runners (/proc/<pid>/environ), prove env -i stripped CANARY_SECRET live.
    proc_env_path = f"/proc/{proc.pid}/environ"
    if os.path.exists(proc_env_path):
        with open(proc_env_path, "rb") as fh:
            if b"CANARY_SECRET" in fh.read():
                raise SystemExit("FAIL: CANARY_SECRET leaked into graphify.serve /proc environ")

    # Step 2b: notifications/initialized
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    # Step 2c: tools/list — exact 10-tool contract
    send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    list_resp = read_response(2)
    tools = list_resp.get("result", {}).get("tools", [])
    tool_names = {t.get("name") for t in tools if isinstance(t, dict)}
    if tool_names != EXPECTED_TOOLS:
        raise SystemExit(
            f"FAIL: unexpected MCP tool surface.\n"
            f"  expected: {sorted(EXPECTED_TOOLS)}\n"
            f"  actual:   {sorted(str(x) for x in tool_names)}\n"
            f"  added:    {sorted(tool_names - EXPECTED_TOOLS)}\n"
            f"  removed:  {sorted(EXPECTED_TOOLS - tool_names)}"
        )
    with open(live_tools_path, "w", encoding="utf-8") as fh:
        json.dump(sorted(tool_names), fh)
        fh.write("\n")

    # Step 2d: tools/call query_graph
    send({
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": {
            "name": "query_graph",
            "arguments": {"question": "Hello"},
        },
    })
    call_resp = read_response(3)
    call_result = call_resp.get("result", {})
    if call_result.get("isError"):
        raise SystemExit(f"FAIL: query_graph returned isError=True: {call_result!r}")
    content = call_result.get("content")
    if not isinstance(content, list) or not content:
        raise SystemExit(f"FAIL: query_graph returned empty content: {call_result!r}")
    if "should-not-leak" in json.dumps(call_result):
        raise SystemExit("FAIL: CANARY_SECRET leaked into query_graph response")
finally:
    try:
        proc.stdin.close()
    except OSError:
        pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    proc.stdout.close()
    proc.stderr.close()

print("  PASS  MCP stdio initialize -> tools/list (exact 10 tools) -> tools/call(query_graph) succeeded")
PY
)

# 3. Verify real check-graphify-use.sh confirms the emitted querylog.
gate_rc=0
gate_out="$(
  cd -- "$ws" &&
    REQUIRED=true \
    FORMAT=querylog \
    QUERY_LOG="$rt/graphify-queries.jsonl" \
    GRAPH="$ws/graphify-out/graph.json" \
    bash "$CHECKER" 2>&1
)" || gate_rc=$?

if [ "$gate_rc" -ne 0 ] || [[ "$gate_out" != *"graphify use confirmed (querylog)"* ]]; then
  echo "FAIL: check-graphify-use.sh failed (rc=$gate_rc): $gate_out" >&2
  exit 1
fi
echo "  PASS  check-graphify-use.sh confirmed querylog ($gate_out)"

# 4. Pinned @google/gemini-cli-core real PolicyEngine + discovery smoke (G2 / G9).
gemini_pins="$(grep -oE '@google/gemini-cli@[0-9][^[:space:]"]+' "$GEMINI_WF" | sort -u)"
gemini_pin_count="$(printf '%s\n' "$gemini_pins" | grep -c . || true)"
if [ "$gemini_pin_count" -ne 1 ]; then
  echo "FAIL: expected exactly 1 @google/gemini-cli pin in $GEMINI_WF, got: $gemini_pins" >&2
  exit 1
fi
gemini_ver="${gemini_pins#@google/gemini-cli@}"

mkdir -p -- "$T/gemini-home/.gemini/policies" "$T/npm-gemini"
chmod 0700 "$T/gemini-home" "$T/gemini-home/.gemini" "$T/gemini-home/.gemini/policies"
extract_gemini_base_settings "$GEMINI_WF" > "$T/gemini-settings.json"
extract_gemini_settings_injector "$GEMINI_WF" > "$T/gemini-inject.py"
# Anchor strictly on the heredoc opener so comments mentioning ci-review-deny.toml never match.
awk -v start='cat > "${HOME}/.gemini/policies/ci-review-deny.toml" <<'\''EOF'\''' '
  index($0, start) { on = 1; next }
  on && /^[[:space:]]*EOF$/ { exit }
  on { sub(/^          /, ""); print }
' "$GEMINI_WF" > "$T/gemini-home/.gemini/policies/ci-review-deny.toml"

for f in "$T/gemini-settings.json" "$T/gemini-inject.py" "$T/gemini-home/.gemini/policies/ci-review-deny.toml"; do
  if [ ! -s "$f" ]; then
    echo "FAIL: failed to extract non-empty $f from $GEMINI_WF" >&2
    exit 1
  fi
done

python3 -I "$T/gemini-inject.py" "$T/gemini-settings.json" "$args_json"
NPM_CONFIG_UPDATE_NOTIFIER=false npm install --silent --no-audit --no-fund --prefix "$T/npm-gemini" "@google/gemini-cli-core@${gemini_ver}"

HOME="$T/gemini-home" node --input-type=module - \
  "$T/npm-gemini/node_modules/@google/gemini-cli-core/dist/index.js" \
  "$T/gemini-settings.json" \
  "$live_tools" \
  "$T/gemini-home/.gemini/policies" <<'JS'
import assert from "node:assert/strict";
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const [coreEntry, settingsPath, liveToolsPath, userPoliciesDir] = process.argv.slice(2);
const {
  createPolicyEngineConfig,
  PolicyEngine,
  ApprovalMode,
  PolicyDecision,
  isEnabled,
  generateValidName,
} = await import(pathToFileURL(coreEntry).href);

const s = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
const liveTools = JSON.parse(fs.readFileSync(liveToolsPath, "utf8"));

const READ_ONLY_GRAPHIFY = [
  "query_graph",
  "get_node",
  "get_neighbors",
  "get_community",
  "god_nodes",
  "graph_stats",
  "shortest_path",
];
const DENIED_GRAPHIFY = ["list_prs", "get_pr_impact", "triage_prs"];
const ALLOWED_BUILTINS = [
  "read_file",
  "read_many_files",
  "glob",
  "grep_search",
  "list_directory",
  "activate_skill",
];
const DENIED_BUILTINS = [
  "run_shell_command",
  "write_file",
  "replace",
  "web_fetch",
  "google_web_search",
  "save_memory",
  "enter_plan_mode",
  "delegate_to_agent",
];

// Discovery filter: isEnabled over live graphify.serve tools.
const enabledLive = liveTools.filter((name) => isEnabled({ name }, "graphify", s.mcpServers.graphify));
const rejectedLive = liveTools.filter((name) => !isEnabled({ name }, "graphify", s.mcpServers.graphify));
assert.deepEqual(
  [...enabledLive].sort(),
  [...READ_ONLY_GRAPHIFY].sort(),
  `isEnabled mismatch: ${JSON.stringify(enabledLive)}`
);
assert.deepEqual(
  [...rejectedLive].sort(),
  [...DENIED_GRAPHIFY].sort(),
  `isEnabled rejection mismatch: ${JSON.stringify(rejectedLive)}`
);

// Naming invariant: generateValidName('graphify_' + t) === 'mcp_graphify_' + t.
for (const t of liveTools) {
  const actual = generateValidName("graphify_" + t);
  const expected = "mcp_graphify_" + t;
  assert.equal(actual, expected, `generateValidName mismatch for ${t}: ${actual} !== ${expected}`);
}

const policySettings = {
  mcp: s.mcp,
  tools: s.tools,
  mcpServers: s.mcpServers,
  policyPaths: [userPoliciesDir],
};
const cfg = await createPolicyEngineConfig(policySettings, ApprovalMode.YOLO, undefined, false);
const engine = new PolicyEngine(cfg);

const allowedMcpFqns = READ_ONLY_GRAPHIFY.map((t) => "mcp_graphify_" + t);
const deniedMcpFqns = DENIED_GRAPHIFY.map((t) => "mcp_graphify_" + t);
const allToolNames = new Set([
  ...ALLOWED_BUILTINS,
  ...DENIED_BUILTINS,
  ...allowedMcpFqns,
  ...deniedMcpFqns,
  "mcp_other_evil",
]);
const toolMetadata = new Map();
for (const name of allToolNames) {
  toolMetadata.set(name, {});
}

const excluded = engine.getExcludedTools(toolMetadata, allToolNames);
const active = [...allToolNames].filter((name) => !excluded.has(name)).sort();
const expectedActive = [...ALLOWED_BUILTINS, ...allowedMcpFqns].sort();
assert.deepEqual(
  active,
  expectedActive,
  `getExcludedTools active surface mismatch.\n  expected: ${JSON.stringify(expectedActive)}\n  actual:   ${JSON.stringify(active)}`
);
for (const denied of [...DENIED_BUILTINS, ...deniedMcpFqns, "mcp_other_evil"]) {
  assert.ok(excluded.has(denied), `expected ${denied} to be excluded by PolicyEngine`);
}

// Runtime check() under both serverName='graphify' and serverName='mcp_graphify'.
for (const serverName of ["graphify", "mcp_graphify"]) {
  for (const fqn of allowedMcpFqns) {
    const res = await engine.check({ name: fqn, args: {} }, serverName);
    assert.equal(
      res.decision,
      PolicyDecision.ALLOW,
      `expected ALLOW for ${fqn} (serverName=${serverName}), got ${JSON.stringify(res)}`
    );
  }
  for (const fqn of [...deniedMcpFqns, "mcp_other_evil"]) {
    const res = await engine.check({ name: fqn, args: {} }, serverName);
    assert.equal(
      res.decision,
      PolicyDecision.DENY,
      `expected DENY for ${fqn} (serverName=${serverName}), got ${JSON.stringify(res)}`
    );
  }
}

// Confirm ci-review-deny.toml actually loaded and fired at user-tier priority 4.999.
const shellRes = await engine.check({ name: "run_shell_command", args: {} }, undefined);
assert.equal(shellRes.decision, PolicyDecision.DENY, `expected DENY for run_shell_command: ${JSON.stringify(shellRes)}`);
assert.ok(
  shellRes.rule && typeof shellRes.rule.priority === "number" && Math.abs(shellRes.rule.priority - 4.999) < 1e-6,
  `expected ci-review-deny.toml priority ~4.999, got: ${JSON.stringify(shellRes)}`
);
JS
echo "  PASS  @google/gemini-cli-core@${gemini_ver} PolicyEngine + isEnabled + ci-review-deny.toml verified"

# 5. Pinned @openai/codex merged config.toml registration smoke (G9 / C1).
codex_pins="$(grep -E '^[[:space:]]*codex-version:[[:space:]]*"[^"]+"' "$CODEX_WF" | sed -E 's/^[[:space:]]*codex-version:[[:space:]]*"([^"]+)".*/\1/' | sort -u)"
codex_pin_count="$(printf '%s\n' "$codex_pins" | grep -c . || true)"
if [ "$codex_pin_count" -ne 1 ]; then
  echo "FAIL: expected exactly 1 codex-version pin in $CODEX_WF, got: $codex_pins" >&2
  exit 1
fi
codex_ver="$codex_pins"

mkdir -p -- "$T/codex-home" "$T/codex-home-bad" "$T/npm-codex"
extract_codex_config_writer "$CODEX_WF" > "$T/codex-write-cfg.py"
if [ ! -s "$T/codex-write-cfg.py" ]; then
  echo "FAIL: failed to extract Codex config writer from $CODEX_WF" >&2
  exit 1
fi
python3 -I "$T/codex-write-cfg.py" "$T/codex-raw.toml" "$args_json"
merge_codex_proxy_config "$T/codex-raw.toml" > "$T/codex-home/config.toml"

NPM_CONFIG_UPDATE_NOTIFIER=false npm install --silent --no-audit --no-fund --prefix "$T/npm-codex" "@openai/codex@${codex_ver}"

codex_bin="$T/npm-codex/node_modules/.bin/codex"
codex_json="$(CODEX_HOME="$T/codex-home" "$codex_bin" mcp get graphify --json)"
python3 -I - "$codex_json" "$args_json" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
expected_args = json.loads(sys.argv[2])
assert data["name"] == "graphify", data
assert data["enabled"] is True, data
assert data["transport"]["command"] == "/usr/bin/env", data["transport"]
assert data["transport"]["args"] == expected_args, (data["transport"]["args"], expected_args)
assert data["enabled_tools"] == [
    "query_graph",
    "get_node",
    "get_neighbors",
    "get_community",
    "god_nodes",
    "graph_stats",
    "shortest_path",
], data["enabled_tools"]
assert data["disabled_tools"] == ["list_prs", "get_pr_impact", "triage_prs"], data["disabled_tools"]
assert float(data["startup_timeout_sec"]) == 60.0, data["startup_timeout_sec"]
assert float(data["tool_timeout_sec"]) == 60.0, data["tool_timeout_sec"]
PY

# Negative test: prove Codex validates default_tools_approval_mode rather than ignoring unknown values.
sed 's/default_tools_approval_mode = "approve"/default_tools_approval_mode = "invalid_mode"/' \
  "$T/codex-home/config.toml" > "$T/codex-home-bad/config.toml"
if ! grep -F -q 'default_tools_approval_mode = "invalid_mode"' "$T/codex-home-bad/config.toml"; then
  echo "FAIL: failed to inject invalid_mode into negative-test Codex config.toml" >&2
  exit 1
fi
bad_rc=0
CODEX_HOME="$T/codex-home-bad" "$codex_bin" mcp get graphify --json >/dev/null 2>&1 || bad_rc=$?
if [ "$bad_rc" -eq 0 ]; then
  echo "FAIL: codex mcp get unexpectedly accepted default_tools_approval_mode = \"invalid_mode\"" >&2
  exit 1
fi
echo "  PASS  @openai/codex@${codex_ver} merged config.toml verified (and invalid default_tools_approval_mode rejected with exit $bad_rc)"

echo
echo "SMOKE_PASSED"
