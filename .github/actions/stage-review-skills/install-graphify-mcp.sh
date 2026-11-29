#!/usr/bin/env bash
# Install the pinned graphify stdio MCP server into a pipx venv (fail-open).
#
# All four PR review workflows (Claude, Codex, Gemini, Grok) run graphify over
# local stdio MCP rather than the CLI, so the version pins and server argv live
# here in one place. mcp is pinned exactly via a pip constraint because
# graphifyy[mcp] leaves it unbounded and mcp 2.x breaks graphify.serve 0.8.35.
#
# Writes `args_json=<json-array>` (compact single-line JSON argv for
# `/usr/bin/env`) to GITHUB_OUTPUT on success (does not modify PATH). The
# emitted argv runs `graphify.serve` under `/usr/bin/env -i` (passing only
# PATH, HOME, and GRAPHIFY_QUERY_LOG* so API keys and GITHUB_TOKEN never reach
# the server) and `python -I` (isolating sys.path from the untrusted PR
# checkout). Optional overrides: GRAPHIFY_GRAPH (default
# `${GITHUB_WORKSPACE:-$(pwd -P)}/graphify-out/graph.json`) and
# GRAPHIFY_QUERY_LOG (default `${RUNNER_TEMP}/graphify-queries.jsonl`).
#
# On failure, warns, removes graphify-out so downstream prompt/gate steps skip
# graphify cleanly, and exits 0.
set -euo pipefail

# Lockstep with graphify-graph.yml's graphify-version default.
GRAPHIFY_VERSION="${GRAPHIFY_VERSION:-0.8.35}"
MCP_VERSION="${MCP_VERSION:-1.30.0}"

constraints="${RUNNER_TEMP:?RUNNER_TEMP is required}/graphify-constraints.txt"
printf 'mcp==%s\n' "$MCP_VERSION" > "$constraints"

constraints_arg="${constraints//\\/\\\\}"
constraints_arg="${constraints_arg//\"/\\\"}"

args_json=""
py=""
# Run pipx from RUNNER_TEMP with PYTHONSAFEPATH=1: pipx's venv_inspect runs
# `venv_python -c` without -I/-P and imports json, so running with cwd in the
# untrusted PR checkout would execute a PR-planted json.py at repo root.
if (cd -- "$RUNNER_TEMP" && PYTHONSAFEPATH=1 pipx install "graphifyy[mcp]==${GRAPHIFY_VERSION}" --pip-args="--constraint=\"${constraints_arg}\""); then
  venvs="$(cd -- "$RUNNER_TEMP" && PYTHONSAFEPATH=1 pipx environment --value PIPX_LOCAL_VENVS 2>/dev/null || true)"
  if [ -n "$venvs" ]; then
    py="${venvs}/graphifyy/bin/python"
  fi
  if [ -n "$py" ] && [ -x "$py" ] && "$py" -I -c 'import importlib.metadata as m, sys; from mcp.server import Server; from mcp.server.stdio import stdio_server; from mcp.types import AnyUrl; import graphify.serve; sys.exit(0 if m.version("mcp") == sys.argv[1] else 1)' "$MCP_VERSION"; then
    graph="${GRAPHIFY_GRAPH:-${GITHUB_WORKSPACE:-$(pwd -P)}/graphify-out/graph.json}"
    query_log="${GRAPHIFY_QUERY_LOG:-${RUNNER_TEMP}/graphify-queries.jsonl}"
    args_json="$(python3 -I -c 'import json, os, sys; py, g, l = sys.argv[1:4]; print(json.dumps(["-i", "PATH=/usr/bin:/bin", "HOME=" + os.environ["HOME"], "GRAPHIFY_QUERY_LOG=" + l, "GRAPHIFY_QUERY_LOG_ENABLE=1", py, "-I", "-m", "graphify.serve", g], separators=(",", ":")))' "$py" "$graph" "$query_log" || true)"
  fi
fi

if [ -n "$args_json" ]; then
  printf 'args_json=%s\n' "$args_json" >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
  echo "graphify MCP server installed (graphifyy[mcp]==${GRAPHIFY_VERSION}, mcp==${MCP_VERSION})"
else
  echo "::warning::graphify MCP server install failed — review continues; graph queries will not run"
  rm -rf graphify-out
fi
