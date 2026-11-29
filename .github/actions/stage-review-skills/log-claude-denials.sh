#!/usr/bin/env bash
# Summarize permission_denials from claude-code-action's execution_file as a
# single sanitized diagnostic line for Actions job logs.
#
# Env:
#   EXEC_FILE — optional path to execution_file (may be unset, empty, missing,
#               or invalid JSON)
#
# Security: reads only the last result entry's permission_denials tool names,
# strictly allowlisted against ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$. Never reads or
# emits tool_input, .result, errors[], secrets, env vars, or PR content.
#
# Exit status: always 0.
set -euo pipefail

EXEC_FILE="${EXEC_FILE:-}"

if ! command -v python3 >/dev/null 2>&1; then
  echo "Claude permission denials: unavailable (execution_file missing or unreadable)"
  exit 0
fi

if [[ -z "$EXEC_FILE" || ! -f "$EXEC_FILE" || ! -r "$EXEC_FILE" ]]; then
  echo "Claude permission denials: unavailable (execution_file missing or unreadable)"
  exit 0
fi

EXEC_FILE="$EXEC_FILE" python3 -I - <<'PY' || echo "Claude permission denials: unavailable (execution_file missing or unreadable)"
import json
import os
import re
import sys

TOOL_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", re.ASCII)

exec_file = os.environ.get("EXEC_FILE", "")
if not exec_file:
    print("Claude permission denials: unavailable (execution_file missing or unreadable)")
    sys.exit(0)

try:
    with open(exec_file, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
    print("Claude permission denials: unavailable (execution_file missing or unreadable)")
    sys.exit(0)

if not isinstance(data, list):
    print("Claude permission denials: unavailable (execution_file missing or unreadable)")
    sys.exit(0)

result = None
for entry in data:
    if isinstance(entry, dict) and entry.get("type") == "result":
        result = entry

if result is None:
    print("Claude permission denials: unavailable (no result entry)")
    sys.exit(0)

raw_denials = result.get("permission_denials")
denials = raw_denials if isinstance(raw_denials, list) else []

counts = {}
for item in denials:
    if not isinstance(item, dict):
        continue
    raw_name = item.get("tool_name")
    if not isinstance(raw_name, str):
        raw_name = item.get("tool")
    if not isinstance(raw_name, str):
        raw_name = ""
    name = raw_name if TOOL_RE.fullmatch(raw_name) else "unrecognized"
    counts[name] = counts.get(name, 0) + 1

total = sum(counts.values())
if total == 0:
    print("Claude permission denials (total=0): none")
else:
    parts = ", ".join(f"{name}={counts[name]}" for name in sorted(counts))
    print(f"Claude permission denials (total={total}): {parts}")
PY
