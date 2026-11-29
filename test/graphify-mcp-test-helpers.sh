#!/usr/bin/env bash
# Shared assertion and fixture helpers for the four graphify MCP workflow
# contract suites (test/{claude,codex,gemini,grok}-graphify-tools.test.sh).
# Source from those suites; not a standalone test file.

# Extract the Purge PR-supplied step body (from its - name: line up to the next step).
extract_purge_step() {
  awk '/- name: Purge PR-supplied/ { on=1; print; next } on && /- name: / { exit } on { print }' "$1"
}

# Verify the Purge PR-supplied step's non-comment lines contain every required literal.
# Strictly scoped to the Purge step (never whole-file), so a mention of .mcp.json
# in a later prompt/comment cannot mask a missing purge rule (F4).
purge_step_has_literals() {
  local wf="$1"
  shift
  local purge_step purge_code lit
  purge_step="$(extract_purge_step "$wf")"
  purge_code="$(printf '%s\n' "$purge_step" | grep -v -E '^[[:space:]]*#' || true)"
  [ -n "$purge_code" ] || return 1
  for lit in "$@"; do
    grep -F -q -- "$lit" <<<"$purge_code" || return 1
  done
}

# Verify the workflow invokes the shared _pw installer before Remove stage-script
# checkout, guards on CHECKOUT_OK, and fails open with rm -rf graphify-out.
workflow_wires_shared_installer() {
  awk '
    /- name: Install graphify MCP server \(pinned, fail-open\)/ { in_step=1; step=NR; next }
    /- name: Remove stage-script checkout/ { remove=NR; in_step=0 }
    in_step && /- name: / { in_step=0 }
    in_step && /_pw\/\.github\/actions\/stage-review-skills\/install-graphify-mcp\.sh/ { saw_script=1 }
    in_step && /CHECKOUT_OK/ { saw_ok=1 }
    in_step && /rm -rf graphify-out/ { saw_rm=1 }
    END { exit(step && remove && step < remove && saw_script && saw_ok && saw_rm ? 0 : 1) }
  ' "$1"
}

# Verify the workflow wires GRAPHIFY_ARGS_JSON from steps.graphify-mcp.outputs.args_json
# and has zero references to the retired outputs.python contract (F2).
workflow_uses_args_json() {
  local wf="$1"
  # shellcheck disable=SC2016  # literal workflow expression
  grep -F -q 'GRAPHIFY_ARGS_JSON: ${{ steps.graphify-mcp.outputs.args_json }}' "$wf" &&
    ! grep -F -q 'steps.graphify-mcp.outputs.python' "$wf"
}

# Verify a workflow config-writer step consumes GRAPHIFY_ARGS_JSON via python3 -I,
# /usr/bin/env, and json.loads(...), does not hand-build the env -i / graphify.serve
# argv inline, and pairs with the shared installer's -I check (F2).
config_step_consumes_args_json() {
  local step_body="$1"
  local installer="$2"
  local step_code
  step_code="$(printf '%s\n' "$step_body" | grep -v -E '^[[:space:]]*#' || true)"
  # shellcheck disable=SC2016  # literal workflow/installer text
  [ -n "$step_code" ] &&
    grep -F -q 'python3 -I - ' <<<"$step_code" &&
    grep -F -q '"/usr/bin/env"' <<<"$step_code" &&
    grep -F -q 'json.loads(' <<<"$step_code" &&
    ! grep -F -q 'GRAPHIFY_QUERY_LOG_ENABLE=1' <<<"$step_code" &&
    ! grep -F -q '"-m", "graphify.serve"' <<<"$step_code" &&
    ! grep -F -q '"graphify.serve"' <<<"$step_code" &&
    grep -F -q '"$py" -I -c '\''import importlib.metadata' "$installer" &&
    grep -F -q 'args_json=' "$installer"
}

# Emit a synthetic compact GRAPHIFY_ARGS_JSON array containing spaces, single
# quotes (o'reilly, o'home dir), and double quotes (dir "quoted") for config-writer
# round-trip tests (F2). Optional $1 overrides the graph path.
synthetic_graphify_args_json() {
  local graph_path="${1:-}"
  python3 -I - "$graph_path" <<'PY'
import json, sys
graph = sys.argv[1] or '/ws/o\'reilly/dir "quoted"/graphify-out/graph.json'
print(json.dumps([
    "-i",
    "PATH=/usr/bin:/bin",
    "HOME=/tmp/o'home dir",
    "GRAPHIFY_QUERY_LOG=/tmp/runner temp/graphify-queries.jsonl",
    "GRAPHIFY_QUERY_LOG_ENABLE=1",
    "/opt/venvs/graphifyy/bin/python",
    "-I",
    "-m",
    "graphify.serve",
    graph,
], separators=(",", ":")))
PY
}

# Extract the base .gemini/settings.json heredoc (SETTINGS_EOF) from gemini-code.yml.
extract_gemini_base_settings() {
  awk -v start="cat > .gemini/settings.json <<'SETTINGS_EOF'" '
    index($0, start) { on = 1; next }
    on && /^[[:space:]]*SETTINGS_EOF$/ { exit }
    on { print }
  ' "$1"
}

# Extract the Python settings injector from gemini-code.yml's Run Gemini PR Review step.
extract_gemini_settings_injector() {
  awk '/- name: Run Gemini PR Review/ { in_step=1; next } in_step && /- name: / { exit } in_step { print }' "$1" |
    awk '
      /python3 -I - \.gemini\/settings\.json "\$GRAPHIFY_ARGS_JSON"/ { on = 1; next }
      on && /^[[:space:]]*PY$/ { exit }
      on { sub(/^          /, ""); print }
    '
}

# Extract the ci-review-deny.toml heredoc from gemini-code.yml, anchored strictly
# on its heredoc opener so comments mentioning ci-review-deny.toml never match.
extract_gemini_ci_deny_policy() {
  awk -v start='cat > "${HOME}/.gemini/policies/ci-review-deny.toml" <<'\''EOF'\''' '
    index($0, start) { on = 1; next }
    on && /^[[:space:]]*EOF$/ { exit }
    on { sub(/^          /, ""); print }
  ' "$1"
}

# Extract the Python TOML config writer from codex-code.yml's Configure graphify step.
extract_codex_config_writer() {
  awk '/- name: Configure graphify MCP server and reset query log/ { in_step=1; next } in_step && /- name: / { exit } in_step { print }' "$1" |
    awk '
      /python3 -I - "\$\{HOME\}\/\.codex\/config\.toml" "\$GRAPHIFY_ARGS_JSON"/ { on = 1; next }
      on && /^[[:space:]]*PY$/ { exit }
      on { sub(/^          /, ""); print }
    '
}

# Mirror openai/codex-action writeProxyConfig.ts: prepend root model_provider
# and append [model_providers.codex-action-responses-proxy] around raw config.toml.
merge_codex_proxy_config() {
  printf 'model_provider = "codex-action-responses-proxy"\n\n'
  cat "$1"
  cat <<'TOML'

[model_providers.codex-action-responses-proxy]
name = "codex-action-responses-proxy"
base_url = "http://127.0.0.1:12345/v1"
wire_api = "responses"
TOML
}
