#!/usr/bin/env bash
#
# Live end-to-end smoke test for the shared graphify MCP server stack (LAB-8389):
#   1. Runs the real install-graphify-mcp.sh into an isolated PIPX_HOME with a
#      space in RUNNER_TEMP (proving F7 --pip-args quoting live) and a PR-planted
#      json.py decoy in the workspace (proving python -I isolation live).
#   2. Spawns the exact /usr/bin/env + args_json command over stdio MCP with a
#      canary secret in the parent env, executes initialize -> tools/list (exact
#      10-tool surface assertion) -> tools/call(query_graph), and exits cleanly.
#   3. Runs the real check-graphify-use.sh (FORMAT=querylog) against the query
#      log emitted by graphify.serve and verifies confirmation.
#
# Requires network access (PyPI via pipx), pipx, and python3.
# Never mutates ~/.local/pipx.
#
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
INSTALLER="$REPO_ROOT/.github/actions/stage-review-skills/install-graphify-mcp.sh"
CHECKER="$REPO_ROOT/.github/actions/stage-review-skills/check-graphify-use.sh"

for cmd in pipx python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found on PATH: $cmd" >&2
    exit 1
  fi
done

for f in "$INSTALLER" "$CHECKER"; do
  if [ ! -f "$f" ]; then
    echo "ERROR: missing required script: $f" >&2
    exit 1
  fi
done

T="$(mktemp -d "${TMPDIR:-/tmp}/smoke-graphify-mcp.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
T="$(cd -- "$T" && pwd -P)"
trap 'T="${T:-}"; case "${T##*/}" in smoke-graphify-mcp.?*) rm -rf -- "$T" ;; esac' EXIT

rt="$T/runner temp"
ws="$T/ws"
out="$T/out"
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
  python3 -I - "$args_json" "$ws" "$T/pipx" <<'PY'
import json
import os
import select
import subprocess
import sys
import time

args_raw, ws, pipx_home = sys.argv[1:4]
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
    # Step 1: initialize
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

    # Step 2: notifications/initialized
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    # Step 3: tools/list — exact 10-tool contract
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

    # Step 4: tools/call query_graph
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
echo
echo "SMOKE_PASSED"
