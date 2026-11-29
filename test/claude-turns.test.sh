#!/usr/bin/env bash
#
# Contract checks for the Claude reviewer turn cap (LAB-8447).
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WF="$REPO_ROOT/.github/workflows/claude-code.yml"

PASS=0
FAIL=0
ok()  { printf '  PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAIL=$((FAIL + 1)); }

echo "claude-turns.test.sh"

# The workflow_call max_turns input, up to the next input.
MAX_TURNS_INPUT="$(awk '/^      max_turns:[[:space:]]*$/ { on = 1; next } on && /^      [A-Za-z0-9_-]+:[[:space:]]*$/ { exit } on { print }' "$WF")"
if printf '%s\n' "$MAX_TURNS_INPUT" | grep -q -E '^[[:space:]]+default: 100[[:space:]]*$'; then
  ok "max_turns defaults to 100"
else
  bad "max_turns defaults to 100" "${MAX_TURNS_INPUT:-no max_turns input}"
fi

if grep -F -q -- '--max-turns ${{ inputs.max_turns }}' "$WF"; then
  ok "review passes inputs.max_turns"
else
  bad "review passes inputs.max_turns" "max_turns input is not wired to --max-turns"
fi

# Job-scoped: other jobs set their own timeout-minutes. TIMEOUT is the job's
# timeout-minutes line with the comment lines directly above it.
TIMEOUT="$(awk '/^  claude-code-action:[[:space:]]*$/ { on = 1; next } on && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { exit } on { print }' "$WF" \
  | awk '/^    #/ { note = note $0 "\n"; next } /^    timeout-minutes:/ { printf "%s%s\n", note, $0; exit } { note = "" }')"
if printf '%s\n' "$TIMEOUT" | grep -q -E '^    timeout-minutes: 30[[:space:]]*$'; then
  ok "claude-code-action timeout is 30 minutes"
else
  bad "claude-code-action timeout is 30 minutes" "${TIMEOUT:-no job-level timeout-minutes}"
fi
if printf '%s\n' "$TIMEOUT" | grep '^    #' | grep -q -F 'default 100' \
  && printf '%s\n' "$TIMEOUT" | grep '^    #' | grep -q -F 'default is 100'; then
  ok "timeout comment states the live default is 100"
else
  bad "timeout comment states the live default is 100" "${TIMEOUT:-no comment}"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
