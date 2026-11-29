#!/usr/bin/env bash
#
# Contract checks for the Grok reviewer CLI pin + turn cap (ENG-8335).
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WF="$REPO_ROOT/.github/workflows/grok-code.yml"

PASS=0
FAIL=0
ok()  { printf '  PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAIL=$((FAIL + 1)); }
# Only a clean miss (grep exit 1) counts as absent; an unreadable file does not.
absent() { grep -F -q -- "$1" "$WF"; [ "$?" -eq 1 ]; }

echo "grok-cli-pin.test.sh"

if grep -F -q 'GROK_VERSION: "1.0.34"' "$WF"; then
  ok "CLI pin is 1.0.34"
else
  bad "CLI pin is 1.0.34" "$(grep -n GROK_VERSION "$WF" || true)"
fi

if grep -F -q 'GROK_SHA256: "be5905e107d2b8b5f3c142d21ecfe4c8fd32a913d2fd551b788707930c4dc80d"' "$WF"; then
  ok "uncompressed sha256 pin present"
else
  bad "uncompressed sha256 pin present" "GROK_SHA256 missing or drifted"
fi

if grep -F -q 'GROK_ZST_SHA256: "6a7946271eb4887f6c07bd4e637628194cf7f13dd5c4dcaadfc47ecdeae06ff1"' "$WF"; then
  ok "zst sha256 pin present"
else
  bad "zst sha256 pin present" "GROK_ZST_SHA256 missing or drifted"
fi

if grep -F -q 'grok-${GROK_VERSION}-linux-x86_64.zst' "$WF"; then
  ok "download URL interpolates GROK_VERSION"
else
  bad "download URL interpolates GROK_VERSION" "URL does not use \${GROK_VERSION}"
fi

if grep -F -q '${GROK_ZST_SHA256}  ${TMP}/grok.zst' "$WF" && grep -F -q 'sha256sum -c -' "$WF"; then
  ok "zst hash is checked with sha256sum -c"
else
  bad "zst hash is checked with sha256sum -c" "zst checksum invocation missing"
fi

if grep -F -q '${GROK_SHA256}  ${TMP}/grok' "$WF"; then
  ok "uncompressed hash is checked with sha256sum -c"
else
  bad "uncompressed hash is checked with sha256sum -c" "binary checksum invocation missing"
fi

if grep -E -q 'curl[[:space:]].*\|[[:space:]]*(bash|sh)|wget[[:space:]].*\|[[:space:]]*(bash|sh)|install\.sh' "$WF"; then
  bad "no installer piped to a shell" "unpinned installer pipeline present"
else
  ok "no installer piped to a shell"
fi

if grep -F -q 'default: "grok-4.7"' "$WF"; then
  ok "default model is grok-4.7"
else
  bad "default model is grok-4.7" "$(grep -n 'default:' "$WF" | head -5 || true)"
fi

if grep -F -q -- '--max-turns 100' "$WF"; then
  ok "flat --max-turns 100"
else
  bad "flat --max-turns 100" "literal 100-turn flag missing"
fi

for gone in 'id: turns' 'steps.turns' '50 + n * 3' '50 + 3' 'MAX_TURNS' '-gt 80'; do
  if absent "$gone"; then
    ok "size-aware turn step removed: no '$gone'"
  else
    bad "size-aware turn step removed: no '$gone'" "$(grep -n -F -- "$gone" "$WF")"
  fi
done

GROK_TIMEOUT="$(awk '/^  grok-review:[[:space:]]*$/ { on = 1; next } on && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { exit } on { print }' "$WF" \
  | awk '/^    #/ { note = note $0 "\n"; next } /^    timeout-minutes:/ { printf "%s%s\n", note, $0; exit } { note = "" }')"
if printf '%s\n' "$GROK_TIMEOUT" | grep -q -E '^    timeout-minutes: 30[[:space:]]*$'; then
  ok "grok-review timeout is 30 minutes"
else
  bad "grok-review timeout is 30 minutes" "${GROK_TIMEOUT:-no job-level timeout-minutes}"
fi
if printf '%s\n' "$GROK_TIMEOUT" | grep '^    #' | grep -q -E '(^|[^0-9])30 min' \
  && printf '%s\n' "$GROK_TIMEOUT" | grep '^    #' | grep -q -E '(^|[^0-9])100 turns'; then
  ok "timeout comment states 30 minutes and 100 turns"
else
  bad "timeout comment states 30 minutes and 100 turns" "${GROK_TIMEOUT:-no comment}"
fi

if grep -F -q -- '--no-auto-update' "$WF"; then
  ok "no-auto-update flag"
else
  bad "no-auto-update flag" "missing --no-auto-update"
fi

if grep -F -q -- '--permission-mode dontAsk' "$WF"; then
  ok "permission-mode dontAsk"
else
  bad "permission-mode dontAsk" "missing"
fi

if grep -F -q -- '--sandbox off' "$WF"; then
  ok "sandbox off (GHA+Harden-Runner compatible)"
else
  bad "sandbox off (GHA+Harden-Runner compatible)" "missing --sandbox off"
fi

if grep -F -q 'Skipping that Read fails the job' "$WF" \
  && ! grep -F -q 'A skill that does not apply is not a failure' "$WF"; then
  ok "prompt requires a Read even when the skill does not apply"
else
  bad "prompt requires a Read even when the skill does not apply" "old skip permission still present"
fi

if grep -F -q -- '--sandbox strict' "$WF"; then
  bad "no sandbox strict" "strict fails on GHA Linux (podman.sock)"
else
  ok "no sandbox strict"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
