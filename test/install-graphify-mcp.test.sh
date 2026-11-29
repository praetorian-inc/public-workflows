#!/usr/bin/env bash
#
# Unit + wiring tests for .github/actions/stage-review-skills/install-graphify-mcp.sh
# (LAB-8389). Uses a stub pipx on PATH — no network, no real pipx.
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCRIPT="$REPO_ROOT/.github/actions/stage-review-skills/install-graphify-mcp.sh"

PASS=0
FAIL=0
ok()  { printf '  PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAIL=$((FAIL + 1)); }

T="$(mktemp -d "${TMPDIR:-/tmp}/install-graphify-mcp.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
trap 'T="${T:-}"; case "${T##*/}" in install-graphify-mcp.?*) rm -rf -- "$T" ;; esac' EXIT

echo "install-graphify-mcp.test.sh"

if [ ! -f "$SCRIPT" ]; then
  echo "ERROR: missing $SCRIPT" >&2
  exit 1
fi

# Static pins
# shellcheck disable=SC2016  # literal script text
if grep -F -q 'GRAPHIFY_VERSION="${GRAPHIFY_VERSION:-0.8.35}"' "$SCRIPT" &&
   grep -F -q 'MCP_VERSION="${MCP_VERSION:-1.30.0}"' "$SCRIPT" &&
   grep -F -q -- '--pip-args="--constraint=${constraints}"' "$SCRIPT" &&
   grep -F -q '"$py" -I -c ' "$SCRIPT"; then
  ok "pins graphifyy[mcp]==0.8.35, mcp==1.30.0 constraint, and python -I check"
else
  bad "pins graphifyy[mcp]==0.8.35, mcp==1.30.0 constraint, and python -I check" "expected pins or -I check missing"
fi

# Build a stub pipx + stub venv python.
mkdir -p "$T/bin" "$T/venvs/graphifyy/bin" "$T/rt" "$T/ws/graphify-out"

cat > "$T/bin/pipx" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${STUB_LOG:?}"
case "${1:-}" in
  install)
    exit "${PIPX_INSTALL_RC:-0}"
    ;;
  environment)
    if [ "${PIPX_ENV_EMPTY:-0}" = "1" ]; then
      exit 0
    fi
    printf '%s\n' "${STUB_VENVS:?}"
    ;;
  *)
    exit 64
    ;;
esac
STUB
chmod +x "$T/bin/pipx"

cat > "$T/venvs/graphifyy/bin/python" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'PY %s\n' "$*" >> "${STUB_LOG:?}"
exit "${STUB_PY_RC:-0}"
STUB
chmod +x "$T/venvs/graphifyy/bin/python"

run_installer() {
  local ws="$1" out="$2" log="$3"
  shift 3
  rm -rf "$ws/graphify-out"
  mkdir -p "$ws/graphify-out"
  printf '{"nodes":[]}\n' > "$ws/graphify-out/graph.json"
  : > "$out"
  : > "$log"
  (cd -- "$ws" && env PATH="$T/bin:$PATH" RUNNER_TEMP="$T/rt" GITHUB_OUTPUT="$out" STUB_LOG="$log" STUB_VENVS="$T/venvs" "$@" bash "$SCRIPT" 2>&1)
}

# Case 1: success
res="$(run_installer "$T/ws" "$T/out1" "$T/log1" PIPX_INSTALL_RC=0 STUB_PY_RC=0)"
rc=$?
want_py="$T/venvs/graphifyy/bin/python"
if [ "$rc" -eq 0 ] &&
   grep -F -x -q "python=${want_py}" "$T/out1" &&
   [ -f "$T/ws/graphify-out/graph.json" ] &&
   grep -F -x -q 'mcp==1.30.0' "$T/rt/graphify-constraints.txt" &&
   grep -F -q "install graphifyy[mcp]==0.8.35 --pip-args=--constraint=$T/rt/graphify-constraints.txt" "$T/log1" &&
   grep -F -q 'PY -I -c ' "$T/log1" &&
   grep -F -q ' 1.30.0' "$T/log1"; then
  ok "success path writes python output, pins constraint, verifies with -I, keeps graph"
else
  bad "success path writes python output, pins constraint, verifies with -I, keeps graph" "rc=$rc out=[$(cat "$T/out1")] log=[$(cat "$T/log1")] res=[$res]"
fi

# Case 2: pipx install fails -> fail-open (exit 0, warning, removes graphify-out, no output)
res="$(run_installer "$T/ws" "$T/out2" "$T/log2" PIPX_INSTALL_RC=1 STUB_PY_RC=0)"
rc=$?
if [ "$rc" -eq 0 ] &&
   [ ! -s "$T/out2" ] &&
   [ ! -e "$T/ws/graphify-out" ] &&
   [[ "$res" == *"::warning::graphify MCP server install failed"* ]]; then
  ok "pipx install failure warns, removes graphify-out, exits 0"
else
  bad "pipx install failure warns, removes graphify-out, exits 0" "rc=$rc out=[$(cat "$T/out2")] res=[$res]"
fi

# Case 3: venv python version/import check fails -> fail-open
res="$(run_installer "$T/ws" "$T/out3" "$T/log3" PIPX_INSTALL_RC=0 STUB_PY_RC=1)"
rc=$?
if [ "$rc" -eq 0 ] &&
   [ ! -s "$T/out3" ] &&
   [ ! -e "$T/ws/graphify-out" ] &&
   [[ "$res" == *"::warning::graphify MCP server install failed"* ]]; then
  ok "import/version check failure warns, removes graphify-out, exits 0"
else
  bad "import/version check failure warns, removes graphify-out, exits 0" "rc=$rc out=[$(cat "$T/out3")] res=[$res]"
fi

# Case 4: pipx environment returns empty -> fail-open
res="$(run_installer "$T/ws" "$T/out4" "$T/log4" PIPX_INSTALL_RC=0 PIPX_ENV_EMPTY=1)"
rc=$?
if [ "$rc" -eq 0 ] &&
   [ ! -s "$T/out4" ] &&
   [ ! -e "$T/ws/graphify-out" ] &&
   [[ "$res" == *"::warning::graphify MCP server install failed"* ]]; then
  ok "empty pipx venvs dir warns, removes graphify-out, exits 0"
else
  bad "empty pipx venvs dir warns, removes graphify-out, exits 0" "rc=$rc out=[$(cat "$T/out4")] res=[$res]"
fi

# Wiring: all four review workflows use the shared installer and none inline pipx install graphifyy.
for bot in claude codex gemini grok; do
  wf="$REPO_ROOT/.github/workflows/$bot-code.yml"
  if grep -F -q '_pw/.github/actions/stage-review-skills/install-graphify-mcp.sh' "$wf" &&
     ! grep -F -q 'pipx install "graphifyy' "$wf"; then
    ok "$bot-code.yml delegates install to shared install-graphify-mcp.sh"
  else
    bad "$bot-code.yml delegates install to shared install-graphify-mcp.sh" "missing shared installer call or inline pipx install remains"
  fi
done

echo
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
