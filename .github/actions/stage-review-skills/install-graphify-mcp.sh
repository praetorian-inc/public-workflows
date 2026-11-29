#!/usr/bin/env bash
# Install the pinned graphify stdio MCP server into a pipx venv (fail-open).
#
# All four PR review workflows (Claude, Codex, Gemini, Grok) run graphify over
# local stdio MCP rather than the CLI, so the version pins live here in one
# place. mcp is pinned exactly via a pip constraint because graphifyy[mcp]
# leaves it unbounded and mcp 2.x breaks graphify.serve 0.8.35.
#
# Writes `python=<venv-python>` to GITHUB_OUTPUT on success (does not modify
# PATH). On failure, warns, removes graphify-out so downstream prompt/gate
# steps skip graphify cleanly, and exits 0.
set -euo pipefail

# Lockstep with graphify-graph.yml's graphify-version default.
GRAPHIFY_VERSION="${GRAPHIFY_VERSION:-0.8.35}"
MCP_VERSION="${MCP_VERSION:-1.30.0}"

constraints="${RUNNER_TEMP:?RUNNER_TEMP is required}/graphify-constraints.txt"
printf 'mcp==%s\n' "$MCP_VERSION" > "$constraints"

py=""
if pipx install "graphifyy[mcp]==${GRAPHIFY_VERSION}" --pip-args="--constraint=${constraints}"; then
  venvs="$(pipx environment --value PIPX_LOCAL_VENVS 2>/dev/null || true)"
  if [ -n "$venvs" ]; then
    py="${venvs}/graphifyy/bin/python"
  fi
  if [ -z "$py" ] || [ ! -x "$py" ] || ! "$py" -I -c 'import importlib.metadata as m, sys; from mcp.server import Server; from mcp.server.stdio import stdio_server; from mcp.types import AnyUrl; import graphify.serve; sys.exit(0 if m.version("mcp") == sys.argv[1] else 1)' "$MCP_VERSION"; then
    py=""
  fi
fi

if [ -n "$py" ]; then
  echo "python=$py" >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
  echo "graphify MCP server installed (graphifyy[mcp]==${GRAPHIFY_VERSION}, mcp==${MCP_VERSION})"
else
  echo "::warning::graphify MCP server install failed — review continues; graph queries will not run"
  rm -rf graphify-out
fi
