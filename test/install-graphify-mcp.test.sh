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

# Static pins + F2/F7 contract
# shellcheck disable=SC2016  # literal script text
if grep -F -q 'GRAPHIFY_VERSION="${GRAPHIFY_VERSION:-0.8.35}"' "$SCRIPT" &&
   grep -F -q 'MCP_VERSION="${MCP_VERSION:-1.30.0}"' "$SCRIPT" &&
   grep -F -q 'constraints_arg="${constraints//\\/\\\\}"' "$SCRIPT" &&
   grep -F -q 'constraints_arg="${constraints_arg//\"/\\\"}"' "$SCRIPT" &&
   grep -F -q -- '--pip-args="--constraint=\"${constraints_arg}\""' "$SCRIPT" &&
   grep -F -q '"$py" -I -c ' "$SCRIPT" &&
   grep -F -q 'args_json="$(python3 -I -c ' "$SCRIPT" &&
   grep -F -q '"-i", "PATH=/usr/bin:/bin", "HOME=" + os.environ["HOME"], "GRAPHIFY_QUERY_LOG=" + l, "GRAPHIFY_QUERY_LOG_ENABLE=1", py, "-I", "-m", "graphify.serve", g' "$SCRIPT" &&
   grep -F -q "printf 'args_json=%s\\n' \"\$args_json\"" "$SCRIPT" &&
   grep -F -q 'rm -rf graphify-out' "$SCRIPT"; then
  ok "pins graphifyy[mcp]==0.8.35, mcp==1.30.0, quoted --constraint, python -I, args_json env -i argv, fail-open cleanup"
else
  bad "pins graphifyy[mcp]==0.8.35, mcp==1.30.0, quoted --constraint, python -I, args_json env -i argv, fail-open cleanup" "expected pins, --pip-args escaping, args_json argv, or fail-open cleanup missing"
fi

# Build a stub pipx + stub venv python.
mkdir -p "$T/bin" "$T/venvs/graphifyy/bin" "$T/rt" "$T/ws/graphify-out"

cat > "$T/bin/pipx" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${STUB_LOG:?}"
for arg in "$@"; do
  case "$arg" in
    --pip-args=*) printf 'PIP_ARG_RAW=%s\n' "${arg#--pip-args=}" >> "${STUB_LOG:?}" ;;
  esac
done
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
  local ws="$1" rt="$2" out="$3" log="$4"
  shift 4
  rm -rf -- "$ws/graphify-out"
  mkdir -p -- "$ws/graphify-out" "$rt"
  printf '{"nodes":[]}\n' > "$ws/graphify-out/graph.json"
  : > "$out"
  : > "$log"
  (cd -- "$ws" && env PATH="$T/bin:$PATH" GITHUB_WORKSPACE="$ws" RUNNER_TEMP="$rt" GITHUB_OUTPUT="$out" STUB_LOG="$log" STUB_VENVS="$T/venvs" "$@" bash "$SCRIPT" 2>&1)
}

# Case 1: success
res="$(run_installer "$T/ws" "$T/rt" "$T/out1" "$T/log1" PIPX_INSTALL_RC=0 STUB_PY_RC=0)"
rc=$?
want_py="$T/venvs/graphifyy/bin/python"
args_json1="$(awk '/^args_json=/ { sub(/^args_json=/, ""); print; exit }' "$T/out1")"
if [ "$rc" -eq 0 ] &&
   [ -n "$args_json1" ] &&
   ! grep -E -q '^python=' "$T/out1" &&
   [ -f "$T/ws/graphify-out/graph.json" ] &&
   grep -F -x -q 'mcp==1.30.0' "$T/rt/graphify-constraints.txt" &&
   grep -F -q "install graphifyy[mcp]==0.8.35 --pip-args=--constraint=\"$T/rt/graphify-constraints.txt\"" "$T/log1" &&
   grep -F -q 'PY -I -c ' "$T/log1" &&
   grep -F -q ' 1.30.0' "$T/log1" &&
   python3 -I - "$args_json1" "$HOME" "$T/rt/graphify-queries.jsonl" "$want_py" "$T/ws/graphify-out/graph.json" <<'PY'
import json, sys
raw, home, qlog, py, graph = sys.argv[1:6]
argv = json.loads(raw)
expected = [
    "-i",
    "PATH=/usr/bin:/bin",
    "HOME=" + home,
    "GRAPHIFY_QUERY_LOG=" + qlog,
    "GRAPHIFY_QUERY_LOG_ENABLE=1",
    py,
    "-I",
    "-m",
    "graphify.serve",
    graph,
]
assert argv == expected, (argv, expected)
PY
then
  ok "success path writes exact 10-element args_json (not python=), quotes --constraint, verifies with -I, keeps graph"
else
  bad "success path writes exact 10-element args_json (not python=), quotes --constraint, verifies with -I, keeps graph" "rc=$rc out=[$(cat "$T/out1")] log=[$(cat "$T/log1")] res=[$res]"
fi

# Case 2: pipx install fails -> fail-open (exit 0, warning, removes graphify-out, no output)
res="$(run_installer "$T/ws" "$T/rt" "$T/out2" "$T/log2" PIPX_INSTALL_RC=1 STUB_PY_RC=0)"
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
res="$(run_installer "$T/ws" "$T/rt" "$T/out3" "$T/log3" PIPX_INSTALL_RC=0 STUB_PY_RC=1)"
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
res="$(run_installer "$T/ws" "$T/rt" "$T/out4" "$T/log4" PIPX_INSTALL_RC=0 PIPX_ENV_EMPTY=1)"
rc=$?
if [ "$rc" -eq 0 ] &&
   [ ! -s "$T/out4" ] &&
   [ ! -e "$T/ws/graphify-out" ] &&
   [[ "$res" == *"::warning::graphify MCP server install failed"* ]]; then
  ok "empty pipx venvs dir warns, removes graphify-out, exits 0"
else
  bad "empty pipx venvs dir warns, removes graphify-out, exits 0" "rc=$rc out=[$(cat "$T/out4")] res=[$res]"
fi

# Case 5 (F7 regression): paths containing spaces, single quotes, and double quotes
ws5="$T/ws \"q\""
rt5="$T/runner temp"
home5="$T/o'home"
mkdir -p -- "$home5"
res="$(run_installer "$ws5" "$rt5" "$T/out5" "$T/log5" HOME="$home5" PIPX_INSTALL_RC=0 STUB_PY_RC=0)"
rc=$?
args_json5="$(awk '/^args_json=/ { sub(/^args_json=/, ""); print; exit }' "$T/out5")"
pip_arg5="$(awk '/^PIP_ARG_RAW=/ { sub(/^PIP_ARG_RAW=/, ""); print; exit }' "$T/log5")"
if [ "$rc" -eq 0 ] &&
   [ -n "$args_json5" ] &&
   [ -n "$pip_arg5" ] &&
   python3 -I - "$args_json5" "$pip_arg5" "$home5" "$rt5" "$want_py" "$ws5" <<'PY'
import json, shlex, sys
raw_args, pip_arg, home, rt, py, ws = sys.argv[1:7]
argv = json.loads(raw_args)
expected_argv = [
    "-i",
    "PATH=/usr/bin:/bin",
    "HOME=" + home,
    "GRAPHIFY_QUERY_LOG=" + rt + "/graphify-queries.jsonl",
    "GRAPHIFY_QUERY_LOG_ENABLE=1",
    py,
    "-I",
    "-m",
    "graphify.serve",
    ws + "/graphify-out/graph.json",
]
assert argv == expected_argv, (argv, expected_argv)
# Exact pipx.main.get_pip_args behavior: strip outer single quotes, then posix shlex.split.
parsed_pip = shlex.split(pip_arg.strip("'"), posix=True)
expected_pip = ["--constraint=" + rt + "/graphify-constraints.txt"]
assert parsed_pip == expected_pip, (parsed_pip, expected_pip)
PY
then
  ok "F7 regression: spaces, single quotes, and double quotes round-trip in args_json and pipx shlex.split --pip-args"
else
  bad "F7 regression: spaces, single quotes, and double quotes round-trip in args_json and pipx shlex.split --pip-args" "rc=$rc out=[$(cat "$T/out5")] log=[$(cat "$T/log5")] res=[$res]"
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
