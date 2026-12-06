#!/usr/bin/env bash
#
# Unit and integration tests for .github/actions/open-pr (ENG-12226).
#
# Exercises .github/actions/open-pr/action.yml (static contract) and
# .github/actions/open-pr/open-pr.sh against a real local bare git repo
# (file:// origin) and a fake `gh` shim on PATH.
#
# Compatible with macOS (Bash 3.2) and Ubuntu runners (Bash 5+).
# Requires: bash, git, jq, python3 with PyYAML.
#
# Usage: bash test/open-pr.test.sh
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
ACTION_YML="$REPO_ROOT/.github/actions/open-pr/action.yml"
SCRIPT="$REPO_ROOT/.github/actions/open-pr/open-pr.sh"

for dep in git jq python3; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERROR: $dep is required" >&2; exit 1; }
done

REAL_GIT="$(command -v git)"

WORKDIR="$(mktemp -d)" || { echo "ERROR: mktemp failed" >&2; exit 1; }
trap 'rm -rf -- "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/fixture-home"

# Isolated real git for fixture setup/inspection (never reads host ~/.gitconfig).
git_isolated() {
  HOME="$WORKDIR/fixture-home" GIT_CONFIG_NOSYSTEM=1 "$REAL_GIT" "$@"
}

PASS=0
FAIL=0
CASE_N=0

ok()  { printf '  PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAIL=$((FAIL + 1)); }
section() { printf '\n%s\n' "$1"; }

read_out() {
  local file="$1" key="$2"
  grep -E "^${key}=" "$file" | tail -n 1 | sed "s/^${key}=//"
}

gh_call_count() {
  local log_dir="$1" subcmd="$2"
  local file="$log_dir/subcommands.log"
  if [ ! -f "$file" ]; then
    printf '0\n'
    return 0
  fi
  if [ -z "$subcmd" ]; then
    wc -l < "$file" | tr -d ' '
  else
    grep -c -F -x -- "$subcmd" "$file" 2>/dev/null || true
  fi
}

# Build a GitHub REST /pulls PR object JSON snippet.
# Usage: pr_json <num> <head_ref> <base_ref> <title> <body> <labels_csv> [head_full] [base_full] [state] [head_sha]
pr_json() {
  local num="$1" head_ref="$2" base_ref="$3" title="$4" body="$5" labels_csv="$6"
  local head_full="${7-example/repo}" base_full="${8-example/repo}" state="${9-open}"
  local head_sha="${10-1111111111111111111111111111111111111111}"
  jq -nc \
    --argjson num "$num" \
    --arg url "https://github.com/${base_full}/pull/${num}" \
    --arg state "$state" \
    --arg title "$title" \
    --arg body "$body" \
    --arg head_ref "$head_ref" \
    --arg head_sha "$head_sha" \
    --arg base_ref "$base_ref" \
    --arg head_full "$head_full" \
    --arg base_full "$base_full" \
    --arg labels_csv "$labels_csv" \
    '{
      number: $num,
      html_url: $url,
      state: $state,
      title: $title,
      body: $body,
      head: {
        ref: $head_ref,
        sha: $head_sha,
        repo: (if $head_full == "NULL" then null else {full_name: $head_full} end)
      },
      base: {
        ref: $base_ref,
        repo: {full_name: $base_full}
      },
      labels: (if $labels_csv == "" then [] else ($labels_csv | split(",") | map({name: .})) end)
    }'
}

# Install fake `gh` shim matching open-pr.sh's REST /pulls + labels API,
# pr create/view/edit/close, and auth git-credential contract.
install_fake_gh() {
  local bin="$WORKDIR/bin"
  mkdir -p "$bin"
  cat > "$bin/gh" <<'GH'
#!/usr/bin/env bash
set -u

fix="${GH_FIXTURE:?}"
log_dir="${GH_LOG_DIR:?}"
mkdir -p "$log_dir"

jq -nc \
  --arg token "${GH_TOKEN-}" \
  --arg input_token "${INPUT_TOKEN-}" \
  --arg repo "${GH_REPO-}" \
  --arg prompt "${GIT_TERMINAL_PROMPT-}" \
  --args \
  '{argv: $ARGS.positional, gh_token: $token, input_token: $input_token, gh_repo: $repo, git_terminal_prompt: $prompt}' \
  -- "$@" >> "$log_dir/calls.jsonl"

cmd="${1:-}"
sub="${2:-}"

if [ "$cmd" = "auth" ] && [ "$sub" = "git-credential" ]; then
  printf 'auth git-credential\n' >> "$log_dir/subcommands.log"
  cat >/dev/null || true
  printf 'protocol=https\nhost=github.com\nusername=x-access-token\npassword=%s\n' "${GH_TOKEN-}"
  exit 0
fi

if [ "$cmd" = "api" ]; then
  method="GET"
  endpoint=""
  input_file=""
  prev=""
  shift
  for arg in "$@"; do
    case "$prev" in
      --method|-X) method="$arg"; prev=""; continue ;;
      --input) input_file="$arg"; prev=""; continue ;;
      -f|-F|-H) prev=""; continue ;;
    esac
    case "$arg" in
      --method|-X|--input|-f|-F|-H) prev="$arg" ;;
      -*) ;;
      *)
        if [ -z "$endpoint" ]; then
          endpoint="$arg"
        fi
        ;;
    esac
  done

  case "${method}:${endpoint}" in
    GET:repos/*/*/pulls)
      printf 'api pulls\n' >> "$log_dir/subcommands.log"
      if [ -f "$fix/pulls.sigterm_pid" ]; then
        target_pid="$(cat "$fix/pulls.sigterm_pid")"
        ls -d "${TMPDIR:-/tmp}"/open-pr.* > "$log_dir/sigterm-tmpdir.txt" 2>/dev/null || true
        kill -TERM "$target_pid" 2>/dev/null || true
        printf '[]\n'
        exit 0
      fi
      if [ -f "$fix/pulls.fail" ]; then
        echo "simulated gh api pulls failure" >&2
        exit 1
      fi
      if [ -f "$fix/pulls.json" ]; then
        cat "$fix/pulls.json"
      else
        printf '[]\n'
      fi
      exit 0
      ;;
    POST:repos/*/*/issues/*/labels)
      printf 'api labels\n' >> "$log_dir/subcommands.log"
      if [ -f "$fix/labels_api.fail" ]; then
        echo "simulated gh api labels failure" >&2
        exit 1
      fi
      if [ -n "$input_file" ] && [ -f "$input_file" ]; then
        cp -- "$input_file" "$log_dir/api-input.json"
      fi
      printf '[]\n'
      exit 0
      ;;
    PATCH:repos/*/*/pulls/*)
      printf 'api pr-patch\n' >> "$log_dir/subcommands.log"
      if [ -f "$fix/pr_patch.fail" ]; then
        echo "simulated gh api pr patch failure" >&2
        exit 1
      fi
      printf '{}\n'
      exit 0
      ;;
  esac
  echo "unexpected gh api invocation: ${method} ${endpoint}" >&2
  exit 99
fi

if [ "$cmd" = "pr" ] && [ "$sub" = "create" ]; then
  printf 'pr create\n' >> "$log_dir/subcommands.log"
  if [ -f "$fix/pr_create.fail" ]; then
    echo "simulated gh pr create failure" >&2
    exit 1
  fi
  prev=""
  for arg in "$@"; do
    if [ "$prev" = "--body-file" ] && [ -f "$arg" ]; then
      cp -- "$arg" "$log_dir/create-body.txt"
    fi
    prev="$arg"
  done
  if [ -f "$fix/pr_create.url" ]; then
    cat "$fix/pr_create.url"
  else
    printf 'https://github.com/example/repo/pull/101\n'
  fi
  exit 0
fi

if [ "$cmd" = "pr" ] && [ "$sub" = "view" ]; then
  printf 'pr view\n' >> "$log_dir/subcommands.log"
  if [ -f "$fix/pr_view.fail" ]; then
    echo "simulated gh pr view failure" >&2
    exit 1
  fi
  jq_expr=""
  prev=""
  for arg in "$@"; do
    if [ "$prev" = "--jq" ]; then
      jq_expr="$arg"
    fi
    prev="$arg"
  done
  json_file="$fix/pr_view.json"
  if [ ! -f "$json_file" ]; then
    json_file="$log_dir/default-pr-view.json"
    printf '{"number":101}\n' > "$json_file"
  fi
  if [ -n "$jq_expr" ]; then
    jq -r "$jq_expr" "$json_file"
  else
    cat "$json_file"
  fi
  exit 0
fi

if [ "$cmd" = "pr" ] && [ "$sub" = "edit" ]; then
  printf 'pr edit\n' >> "$log_dir/subcommands.log"
  if [ -f "$fix/pr_edit.fail" ]; then
    echo "simulated gh pr edit failure" >&2
    exit 1
  fi
  prev=""
  for arg in "$@"; do
    if [ "$prev" = "--body-file" ] && [ -f "$arg" ]; then
      cp -- "$arg" "$log_dir/edit-body.txt"
    fi
    prev="$arg"
  done
  exit 0
fi

if [ "$cmd" = "pr" ] && [ "$sub" = "close" ]; then
  printf 'pr close\n' >> "$log_dir/subcommands.log"
  if [ -f "$fix/pr_close.fail" ]; then
    echo "simulated gh pr close failure" >&2
    exit 1
  fi
  exit 0
fi

if [ "$cmd" = "pr" ] && [ "$sub" = "comment" ]; then
  printf 'pr comment\n' >> "$log_dir/subcommands.log"
  if [ -f "$fix/pr_comment.fail" ]; then
    echo "simulated gh pr comment failure" >&2
    exit 1
  fi
  exit 0
fi

echo "unexpected gh invocation: $*" >&2
exit 99
GH
  chmod +x "$bin/gh"
}

# Install an opt-in git wrapper used only by tests that inspect push args or
# deterministically inject a concurrent remote push between git phases.
install_git_wrapper() {
  local wrap="$WORKDIR/gitwrap"
  mkdir -p "$wrap"
  cat > "$wrap/git" <<'GITWRAP'
#!/usr/bin/env bash
set -u

real_git="${REAL_GIT:?}"

# Identify git subcommand past leading -c/-C/flag options.
subcmd=""
skip_next=0
for arg in "$@"; do
  if [ "$skip_next" -eq 1 ]; then
    skip_next=0
    continue
  fi
  case "$arg" in
    -c|-C|--git-dir|--work-tree|--namespace|--config-env)
      skip_next=1
      ;;
    -*)
      ;;
    *)
      subcmd="$arg"
      break
      ;;
  esac
done

if [ -n "${GIT_ARGS_LOG:-}" ]; then
  jq -nc \
    --arg sub "$subcmd" \
    --arg input_token "${INPUT_TOKEN-}" \
    --arg gh_token "${GH_TOKEN-}" \
    --args \
    '{subcmd: $sub, argv: $ARGS.positional, input_token: $input_token, gh_token: $gh_token}' \
    -- "$@" >> "$GIT_ARGS_LOG"
fi

if [ -n "${GIT_FAIL_SUBCMD:-}" ] && [ "$subcmd" = "$GIT_FAIL_SUBCMD" ]; then
  echo "simulated git ${subcmd} failure" >&2
  exit "${GIT_FAIL_RC:-128}"
fi

rc=0
"$real_git" "$@" || rc=$?

if [ "$rc" -eq 0 ] && [ -n "${GIT_RACE_TRIGGER:-}" ] && [ "$subcmd" = "$GIT_RACE_TRIGGER" ]; then
  sentinel="${GIT_RACE_SENTINEL:?}"
  if [ ! -f "$sentinel" ]; then
    : > "$sentinel"
    pusher="${GIT_RACE_PUSHER:?}"
    branch="${GIT_RACE_BRANCH:?}"
    "$real_git" -C "$pusher" push -q origin "HEAD:refs/heads/$branch" >/dev/null 2>&1 || true
  fi
fi

exit "$rc"
GITWRAP
  chmod +x "$wrap/git"
}

# Build one base bare-origin + clone template so per-case setup is fast and isolated.
init_template() {
  local tpl="$WORKDIR/template"
  local origin="$tpl/origin.git"
  local repo="$tpl/repo"
  mkdir -p "$tpl"
  git_isolated init -q --bare -b main "$origin"
  git_isolated clone -q "file://$origin" "$repo" 2>/dev/null
  mkdir -p "$repo/docs" "$repo/outside"
  printf 'keep-v1\n' > "$repo/docs/keep.txt"
  printf 'edit-v1\n' > "$repo/docs/edit.txt"
  printf 'remove-v1\n' > "$repo/docs/remove.txt"
  printf 'outside-v1\n' > "$repo/outside/tracked.txt"
  git_isolated -C "$repo" add -A
  git_isolated -C "$repo" \
    -c user.name="Fixture Seed" \
    -c user.email="seed@example.com" \
    -c commit.gpgsign=false \
    commit -q -m "initial commit"
  git_isolated -C "$repo" push -q -u origin main
}

# new_case [detached|attached]
# Populates T, ORIGIN, REPO, FIX, GHLOG, HOME_DIR, OUT_FILE for an isolated case.
new_case() {
  local mode="${1:-attached}"
  CASE_N=$((CASE_N + 1))
  T="$WORKDIR/case-$CASE_N"
  ORIGIN="$T/origin.git"
  REPO="$T/repo"
  FIX="$T/fix"
  GHLOG="$T/ghlog"
  HOME_DIR="$T/home"
  OUT_FILE="$T/github_output"

  cp -R "$WORKDIR/template" "$T"
  mkdir -p "$FIX" "$GHLOG" "$HOME_DIR"
  : > "$OUT_FILE"
  git_isolated -C "$REPO" remote set-url origin "file://$ORIGIN"

  if [ "$mode" = "detached" ]; then
    git_isolated -C "$REPO" checkout -q --detach HEAD
  fi
}

# run_open_pr [KEY=VAL overrides...]
# Runs open-pr.sh inside $REPO with hermetic HOME, clean default inputs, fake gh
# on PATH, and optional KEY=VAL overrides passed via env (no subshell export).
run_open_pr() {
  local extra_path="$WORKDIR/bin"
  if [ "${USE_GIT_WRAPPER:-0}" = "1" ]; then
    extra_path="$WORKDIR/gitwrap:$WORKDIR/bin"
  fi
  local -a env_args=(
    "HOME=$HOME_DIR"
    "GIT_CONFIG_NOSYSTEM=1"
    "PATH=$extra_path:$PATH"
    "REAL_GIT=$REAL_GIT"
    "GH_FIXTURE=$FIX"
    "GH_LOG_DIR=$GHLOG"
    "GITHUB_REPOSITORY=example/repo"
    "INPUT_TOKEN=ghs_test_ephemeral_token_0001"
    "INPUT_BRANCH=auto/update"
    "INPUT_BRANCH_SUFFIX="
    "INPUT_BASE=main"
    "INPUT_ADD_PATHS="
    "INPUT_COMMIT_MESSAGE=chore: automated update"
    "INPUT_TITLE=chore: automated update"
    "INPUT_BODY=Automated PR body"
    "INPUT_BODY_FILE="
    "INPUT_LABELS="
    "INPUT_DRAFT=false"
    "INPUT_DELETE_BRANCH=false"
    "INPUT_AUTHOR_NAME=github-actions[bot]"
    "INPUT_AUTHOR_EMAIL=41898282+github-actions[bot]@users.noreply.github.com"
  )
  if [ "${UNSET_GITHUB_OUTPUT:-0}" != "1" ]; then
    env_args+=("GITHUB_OUTPUT=$OUT_FILE")
  fi
  RUN_RC=0
  (
    cd "$REPO" || exit 99
    unset GH_REPO GH_HOST GITHUB_SERVER_URL GITHUB_REPOSITORY GITHUB_OUTPUT \
      GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN \
      INPUT_TOKEN INPUT_BRANCH INPUT_BRANCH_SUFFIX INPUT_BASE \
      INPUT_ADD_PATHS INPUT_COMMIT_MESSAGE INPUT_TITLE INPUT_BODY \
      INPUT_BODY_FILE INPUT_LABELS INPUT_DRAFT INPUT_DELETE_BRANCH \
      INPUT_AUTHOR_NAME INPUT_AUTHOR_EMAIL || true
    if [ -n "${RECORD_SCRIPT_PID_FILE:-}" ]; then
      # shellcheck disable=SC2016  # inner bash expands $$ and $1/$@ intentionally
      env "${env_args[@]}" "${@+"$@"}" \
        bash -c 'printf "%s\n" "$$" > "$1"; shift; exec bash "$@"' _ "$RECORD_SCRIPT_PID_FILE" "$SCRIPT"
    else
      env "${env_args[@]}" "${@+"$@"}" bash "$SCRIPT"
    fi
  ) >"$T/stdout" 2>"$T/stderr" || RUN_RC=$?
}

# Push a commit directly to $ORIGIN on a named branch without touching $REPO.
seed_remote_branch() {
  local branch="$1"
  local file_rel="$2"
  local content="$3"
  local msg="${4:-seed remote branch}"
  local tmp_clone="$T/seed-${CASE_N}-${RANDOM}"
  git_isolated clone -q "file://$ORIGIN" "$tmp_clone" 2>/dev/null
  git_isolated -C "$tmp_clone" checkout -q -b "$branch"
  mkdir -p "$(dirname "$tmp_clone/$file_rel")"
  printf '%s' "$content" > "$tmp_clone/$file_rel"
  git_isolated -C "$tmp_clone" add -A
  git_isolated -C "$tmp_clone" \
    -c user.name="Seed Bot" \
    -c user.email="seed@example.com" \
    -c commit.gpgsign=false \
    commit -q -m "$msg"
  git_isolated -C "$tmp_clone" push -q origin "HEAD:refs/heads/$branch"
  git_isolated -C "$tmp_clone" rev-parse HEAD
}

# Advance origin/main on an unrelated file and re-detach $REPO at the new tip.
advance_origin_main() {
  local file_rel="$1"
  local content="$2"
  local msg="${3:-advance main}"
  local adv_clone="$T/adv-main-${CASE_N}-${RANDOM}"
  git_isolated clone -q "file://$ORIGIN" "$adv_clone" 2>/dev/null
  mkdir -p "$(dirname "$adv_clone/$file_rel")"
  printf '%s' "$content" > "$adv_clone/$file_rel"
  git_isolated -C "$adv_clone" add -A
  git_isolated -C "$adv_clone" \
    -c user.name="Main Author" \
    -c user.email="main@example.com" \
    -c commit.gpgsign=false \
    commit -q -m "$msg"
  git_isolated -C "$adv_clone" push -q origin main
  git_isolated -C "$REPO" fetch -q origin main
  git_isolated -C "$REPO" checkout -q --detach FETCH_HEAD
  git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/main
}

push_used_lease() {
  local log_file="$1" branch="$2" expected_oid="$3"
  [ -f "$log_file" ] || return 1
  EXPECTED_LEASE="--force-with-lease=refs/heads/${branch}:${expected_oid}" python3 -I - "$log_file" <<'PY'
import json, os, sys
want = os.environ["EXPECTED_LEASE"]
pushes = [json.loads(l)["argv"] for l in open(sys.argv[1], encoding="utf-8") if json.loads(l)["subcmd"] == "push"]
assert len(pushes) == 1 and want in pushes[0], (want, pushes)
PY
}

install_fake_gh
install_git_wrapper
init_template

# ===========================================================================
# 1. Static contract checks on action.yml and open-pr.sh
# ===========================================================================
section "1. Static contract — action.yml and open-pr.sh"

python3 - "$ACTION_YML" > "$WORKDIR/static.tsv" <<'PY' || { echo "ERROR: static check failed" >&2; exit 1; }
import sys
import yaml

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = yaml.safe_load(fh)


def emit(name, cond, detail=""):
    if cond:
        print("PASS\t%s" % name)
    else:
        print("FAIL\t%s\t%s" % (name, str(detail).replace("\n", " ")))


runs = doc.get("runs") or {}
steps = runs.get("steps") or []
run_steps = [s for s in steps if isinstance(s, dict) and "run" in s]

emit("runs.using is composite", runs.get("using") == "composite", f"got {runs.get('using')!r}")
emit("at least one run: step exists", len(run_steps) >= 1, f"found {len(run_steps)}")

bad_expr = [
    s.get("name", "<unnamed>")
    for s in run_steps
    if "${{" in str(s.get("run") or "")
]
emit("zero ${{ }} expressions in any run: block", len(bad_expr) == 0, f"found in: {bad_expr}")

bad_shell = [
    s.get("name", "<unnamed>")
    for s in run_steps
    if s.get("shell") != "bash"
]
emit("every run: step specifies shell: bash", len(bad_shell) == 0, f"bad shell: {bad_shell}")

want_inputs = {
    "token", "branch", "branch-suffix", "base", "add-paths", "commit-message",
    "title", "body", "body-file", "labels", "draft", "delete-branch",
    "author-name", "author-email",
}
got_inputs = set((doc.get("inputs") or {}).keys())
emit("all 14 expected inputs declared", got_inputs == want_inputs, f"got={sorted(got_inputs)}")

want_outputs = {"pull-request-number", "pull-request-url", "pull-request-operation", "branch"}
got_outputs = set((doc.get("outputs") or {}).keys())
emit("all 4 expected outputs declared", got_outputs == want_outputs, f"got={sorted(got_outputs)}")

step_env = (run_steps[0].get("env") or {}) if run_steps else {}
want_env_keys = {f"INPUT_{k.upper().replace('-', '_')}" for k in want_inputs} | {"ACTION_PATH"}
emit("run step env: forwards all 14 inputs and ACTION_PATH", set(step_env.keys()) == want_env_keys, f"got={sorted(step_env.keys())}")
PY

while IFS=$'\t' read -r verdict name detail; do
  if [ "$verdict" = "PASS" ]; then
    ok "$name"
  else
    bad "$name" "$detail"
  fi
done < "$WORKDIR/static.tsv"

if bash -n "$SCRIPT" 2>"$WORKDIR/syntax.err"; then
  ok "bash -n open-pr.sh passes"
else
  bad "bash -n open-pr.sh" "$(cat "$WORKDIR/syntax.err")"
fi

if grep -F -q 'ENVIRON["REF"]' "$SCRIPT" && ! grep -E -q 'awk[[:space:]]+-v[[:space:]]+ref=' "$SCRIPT"; then
  ok "R2-F4b: resolve_remote_head_oid passes ref via ENVIRON[\"REF\"] (no awk -v escape parsing)"
else
  bad "R2-F4b awk ENVIRON[REF]" "expected ENVIRON[\"REF\"] and zero awk -v ref= in open-pr.sh"
fi

# ===========================================================================
# 2. Fail-closed input validation
# ===========================================================================
section "2. Fail-closed input validation (non-zero exit + zero mutations/gh calls)"

new_case detached
printf 'dirty-change\n' > "$REPO/docs/edit.txt"
VAL_VALID_BODY="$T/valid-body.md"
printf 'Body from file\n' > "$VAL_VALID_BODY"
VAL_LINK_BODY="$T/link-body.md"
ln -s "$VAL_VALID_BODY" "$VAL_LINK_BODY"

assert_invalid_input() {
  local label="$1"
  shift
  local head_before refs_before head_after refs_after staged_after gh_calls
  rm -rf -- "$GHLOG"
  mkdir -p "$GHLOG"
  : > "$OUT_FILE"
  head_before="$(git_isolated -C "$REPO" rev-parse HEAD)"
  refs_before="$(git_isolated --git-dir="$ORIGIN" for-each-ref --format='%(refname) %(objectname)')"

  run_open_pr "$@"

  head_after="$(git_isolated -C "$REPO" rev-parse HEAD)"
  refs_after="$(git_isolated --git-dir="$ORIGIN" for-each-ref --format='%(refname) %(objectname)')"
  staged_after="$(git_isolated -C "$REPO" diff --cached --name-only)"
  gh_calls="$(gh_call_count "$GHLOG" "")"

  if [ "$RUN_RC" -ne 0 ] \
    && [ "$head_before" = "$head_after" ] \
    && [ "$refs_before" = "$refs_after" ] \
    && [ -z "$staged_after" ] \
    && [ "$gh_calls" = "0" ] \
    && [ ! -s "$OUT_FILE" ]; then
    ok "rejects ${label}"
  else
    bad "rejects ${label}" "rc=$RUN_RC head_same=$([ "$head_before" = "$head_after" ] && echo yes || echo no) refs_same=$([ "$refs_before" = "$refs_after" ] && echo yes || echo no) staged='$staged_after' gh_calls=$gh_calls out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
    git_isolated -C "$REPO" reset -q "$head_before" || true
  fi
}

assert_invalid_input "empty token" INPUT_TOKEN=""
assert_invalid_input "multiline token (LF)" INPUT_TOKEN=$'tok-a\ntok-b'
assert_invalid_input "multiline token (CR)" INPUT_TOKEN=$'tok-a\rtok-b'
assert_invalid_input "empty branch" INPUT_BRANCH=""
assert_invalid_input "branch == base (main)" INPUT_BRANCH="main" INPUT_BASE="main"
assert_invalid_input "dash-leading branch (--force)" INPUT_BRANCH="--force"
assert_invalid_input "refs/heads/foo branch" INPUT_BRANCH="refs/heads/foo"
assert_invalid_input "invalid git ref branch (a..b)" INPUT_BRANCH="a..b"
assert_invalid_input "invalid git ref branch (foo bar)" INPUT_BRANCH="foo bar"
assert_invalid_input 'invalid git ref branch with backslash (auto/a\tb) (R2-F4b)' 'INPUT_BRANCH=auto/a\tb'
assert_invalid_input "invalid base (--bad)" INPUT_BASE="--bad"
assert_invalid_input "invalid base (refs/heads/main)" INPUT_BASE="refs/heads/main"
assert_invalid_input "empty base" INPUT_BASE=""
assert_invalid_input "invalid branch-suffix (random)" INPUT_BRANCH_SUFFIX="random"
assert_invalid_input "invalid draft boolean (yes)" INPUT_DRAFT="yes"
assert_invalid_input "invalid delete-branch boolean (1)" INPUT_DELETE_BRANCH="1"
assert_invalid_input "empty commit-message" INPUT_COMMIT_MESSAGE=""
assert_invalid_input "whitespace-only commit-message" INPUT_COMMIT_MESSAGE="   "
assert_invalid_input "empty title" INPUT_TITLE=""
assert_invalid_input "multiline title" INPUT_TITLE=$'first line\nsecond line'
assert_invalid_input "empty author-name" INPUT_AUTHOR_NAME=""
assert_invalid_input "multiline author-name" INPUT_AUTHOR_NAME=$'bot\nextra'
assert_invalid_input "empty author-email" INPUT_AUTHOR_EMAIL=""
assert_invalid_input "multiline author-email" INPUT_AUTHOR_EMAIL=$'bot@example.com\nextra'
assert_invalid_input "both body and body-file set" INPUT_BODY="inline" INPUT_BODY_FILE="$VAL_VALID_BODY"
assert_invalid_input "body-file set to '-'" INPUT_BODY="" INPUT_BODY_FILE="-"
assert_invalid_input "nonexistent body-file" INPUT_BODY="" INPUT_BODY_FILE="$T/does-not-exist.md"
assert_invalid_input "symlink body-file" INPUT_BODY="" INPUT_BODY_FILE="$VAL_LINK_BODY"
assert_invalid_input "add-paths whitespace/newline-only (V2a)" INPUT_ADD_PATHS=$'   \n\t '
assert_invalid_input "add-paths containing -flag" INPUT_ADD_PATHS="-flag"
assert_invalid_input "add-paths containing /etc/passwd" INPUT_ADD_PATHS="/etc/passwd"
assert_invalid_input "add-paths containing ../escape" INPUT_ADD_PATHS="../escape"
assert_invalid_input "add-paths containing a/../b" INPUT_ADD_PATHS="a/../b"
assert_invalid_input "multiline add-paths with traversal on line 2" INPUT_ADD_PATHS=$'docs/edit.txt\n../escape'
assert_invalid_input "add-paths git pathspec magic :(exclude)docs (V2b)" INPUT_ADD_PATHS=":(exclude)docs"
assert_invalid_input "add-paths git pathspec magic :!docs (V2b)" INPUT_ADD_PATHS=":!docs"
assert_invalid_input "add-paths git pathspec magic :(top)../escape (V2b)" INPUT_ADD_PATHS=":(top)../escape"
assert_invalid_input "add-paths control character (V2b)" INPUT_ADD_PATHS=$'docs/edit.txt\x07'
assert_invalid_input "labels containing -flag" INPUT_LABELS="-flag"
assert_invalid_input "labels containing control character" INPUT_LABELS=$'auto\x07label'

# ===========================================================================
# 3. No-op & stale-PR close (delete-branch)
# ===========================================================================
section "3. No-op and stale-PR close (delete-branch)"

# 3a. Clean working tree -> no-op
new_case detached
refs_before="$(git_isolated --git-dir="$ORIGIN" for-each-ref --format='%(refname) %(objectname)')"
run_open_pr
refs_after="$(git_isolated --git-dir="$ORIGIN" for-each-ref --format='%(refname) %(objectname)')"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && [ -z "$(read_out "$OUT_FILE" pull-request-number)" ] \
  && [ -z "$(read_out "$OUT_FILE" pull-request-url)" ] \
  && [ "$(read_out "$OUT_FILE" branch)" = "auto/update" ] \
  && [ "$refs_before" = "$refs_after" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "")" = "0" ]; then
  ok "clean tree exits 0, operation=none, zero pushes, zero gh calls"
else
  bad "clean tree no-op" "rc=$RUN_RC op=$(read_out "$OUT_FILE" pull-request-operation) gh=$(gh_call_count "$GHLOG" "") stderr=$(cat "$T/stderr")"
fi

# 3b (R2-F1 / R3-F4). Clean tree + delete-branch=true + remote branch matches head.sha -> delete remote first, PATCH closed, comment
new_case detached
close_oid="$(seed_remote_branch "auto/update" "docs/edit.txt" $'stale-v2\n')"
printf '[%s]\n' "$(pr_json 42 "auto/update" "main" "Stale PR" "Body" "" "example/repo" "example/repo" "open" "$close_oid")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr INPUT_DELETE_BRANCH="true"
close_argv_ok=0
if [ -f "$GHLOG/calls.jsonl" ] && python3 -I - "$GHLOG/calls.jsonl" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
argvs = [r["argv"] for r in records]
pulls = [a for a in argvs if a[:4] == ["api", "--method", "GET", "repos/example/repo/pulls"]]
assert len(pulls) == 1 and "head=example:auto/update" in pulls[0], pulls
assert not any(a[:2] == ["pr", "close"] for a in argvs), argvs
patch_idx = next(i for i, a in enumerate(argvs) if a[:4] == ["api", "--method", "PATCH", "repos/example/repo/pulls/42"])
assert "state=closed" in argvs[patch_idx], argvs[patch_idx]
comment_idx = next(i for i, a in enumerate(argvs) if a[:2] == ["pr", "comment"])
c = argvs[comment_idx]
assert patch_idx < comment_idx and "42" in c and c[c.index("--body") + 1] == "Closing automatically because no changes remain relative to main.", c
PY
then
  close_argv_ok=1
fi
close_push_ok=0
if [ -f "$T/git-args.jsonl" ] && CLOSE_OID="$close_oid" python3 -I - "$T/git-args.jsonl" <<'PY'
import json, os, sys
want_lease = f"--force-with-lease=refs/heads/auto/update:{os.environ['CLOSE_OID']}"
pushes = [json.loads(l)["argv"] for l in open(sys.argv[1], encoding="utf-8") if json.loads(l)["subcmd"] == "push"]
assert len(pushes) == 1, pushes
p = pushes[0]
assert "--no-verify" in p and want_lease in p and ":refs/heads/auto/update" in p, p
PY
then
  close_push_ok=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$close_argv_ok" -eq 1 ] \
  && [ "$close_push_ok" -eq 1 ] \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/update >/dev/null 2>&1 \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "closed" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "42" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-url)" = "https://github.com/example/repo/pull/42" ] \
  && [ "$(read_out "$OUT_FILE" branch)" = "auto/update" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ]; then
  ok "R2-F1/R3-F4: delete-branch=true deletes remote via head.sha lease, then PATCHes PR closed and comments"
else
  bad "R2-F1/R3-F4 delete-branch close same-repo PR" "rc=$RUN_RC close_ok=$close_argv_ok push_ok=$close_push_ok op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 3b2 (R2-F1 / R3-F4). Both local and remote branch exist -> deletes remote branch only, preserves local branch untouched
new_case attached
local_branch_oid="$(git_isolated -C "$REPO" rev-parse HEAD)"
git_isolated -C "$REPO" branch "auto/local-keep" "$local_branch_oid"
keep_remote_oid="$(seed_remote_branch "auto/local-keep" "docs/edit.txt" $'stale-remote\n')"
printf '[%s]\n' "$(pr_json 43 "auto/local-keep" "main" "Local keep PR" "Body" "" "example/repo" "example/repo" "open" "$keep_remote_oid")" > "$FIX/pulls.json"
run_open_pr INPUT_BRANCH="auto/local-keep" INPUT_DELETE_BRANCH="true"
local_after="$(git_isolated -C "$REPO" rev-parse --verify refs/heads/auto/local-keep 2>/dev/null || true)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(gh_call_count "$GHLOG" "api pr-patch")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr comment")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/local-keep >/dev/null 2>&1 \
  && [ "$local_after" = "$local_branch_oid" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "closed" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "43" ]; then
  ok "R2-F1/R3-F4: delete-branch=true deletes remote branch on origin while leaving local branch untouched"
else
  bad "R2-F1/R3-F4 local branch preserved" "rc=$RUN_RC local_after=$local_after want=$local_branch_oid stderr=$(cat "$T/stderr")"
fi

# 3b3 (R2-F1 / R3-F4). Open PR exists but remote branch is already absent -> uses gh pr close --comment without pushing
new_case detached
printf '[%s]\n' "$(pr_json 44 "auto/already-gone" "main" "Gone branch PR" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr INPUT_BRANCH="auto/already-gone" INPUT_DELETE_BRANCH="true"
zero_pushes=0
if [ -f "$T/git-args.jsonl" ] && python3 -I - "$T/git-args.jsonl" <<'PY'
import json, sys
pushes = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if json.loads(l)["subcmd"] == "push"]
assert len(pushes) == 0, pushes
PY
then
  zero_pushes=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$zero_pushes" -eq 1 ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "api pr-patch")" = "0" ] \
  && ! grep -F -q '"--delete-branch"' "$GHLOG/calls.jsonl" \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "closed" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "44" ]; then
  ok "R2-F1/R3-F4: delete-branch=true uses gh pr close --comment with zero pushes when remote branch is absent"
else
  bad "R2-F1/R3-F4 remote already absent" "rc=$RUN_RC zero_pushes=$zero_pushes op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 3b4 (R3-F4). Remote branch moved past find_open_pr's head.sha -> fails closed, zero PATCH/close/delete calls
new_case detached
moved_oid="$(seed_remote_branch "auto/moved-head" "docs/edit.txt" $'new-commit\n')"
printf '[%s]\n' "$(pr_json 45 "auto/moved-head" "main" "Stale sha PR" "Body" "" "example/repo" "example/repo" "open" "2222222222222222222222222222222222222222")" > "$FIX/pulls.json"
run_open_pr INPUT_BRANCH="auto/moved-head" INPUT_DELETE_BRANCH="true"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/moved-head 2>/dev/null || true)" = "$moved_oid" ] \
  && [ "$(gh_call_count "$GHLOG" "api pr-patch")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr comment")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "R3-F4: remote branch moved past PR head.sha fails closed without deleting branch or closing PR"
else
  bad "R3-F4 head.sha mismatch" "rc=$RUN_RC patch=$(gh_call_count "$GHLOG" "api pr-patch") close=$(gh_call_count "$GHLOG" "pr close") stderr=$(cat "$T/stderr")"
fi

# 3b5 (R3-F4). Remote branch delete push fails -> fails closed, zero PATCH/close/comment calls (PR stays open)
new_case detached
del_fail_oid="$(seed_remote_branch "auto/del-fail" "docs/edit.txt" $'keep-open\n')"
printf '[%s]\n' "$(pr_json 46 "auto/del-fail" "main" "Delete fails PR" "Body" "" "example/repo" "example/repo" "open" "$del_fail_oid")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_FAIL_SUBCMD="push" GIT_FAIL_RC="1" run_open_pr INPUT_BRANCH="auto/del-fail" INPUT_DELETE_BRANCH="true"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/del-fail 2>/dev/null || true)" = "$del_fail_oid" ] \
  && [ "$(gh_call_count "$GHLOG" "api pr-patch")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr comment")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "R3-F4: failed remote branch delete leaves PR open (zero PATCH/close/comment calls)"
else
  bad "R3-F4 remote delete failure" "rc=$RUN_RC patch=$(gh_call_count "$GHLOG" "api pr-patch") close=$(gh_call_count "$GHLOG" "pr close") stderr=$(cat "$T/stderr")"
fi

# 3b6 (R3-F3). Failing git ls-remote (exit 128) in Phase 3 fails closed on Bash 3.2
new_case detached
printf '[%s]\n' "$(pr_json 47 "auto/lsfail-p3" "main" "ls-remote fail PR" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_FAIL_SUBCMD="ls-remote" GIT_FAIL_RC="128" run_open_pr INPUT_BRANCH="auto/lsfail-p3" INPUT_DELETE_BRANCH="true"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$(gh_call_count "$GHLOG" "api pr-patch")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "R3-F3: failing git ls-remote (exit 128) in Phase 3 delete-branch fails closed"
else
  bad "R3-F3 Phase 3 ls-remote fail" "rc=$RUN_RC close=$(gh_call_count "$GHLOG" "pr close") stderr=$(cat "$T/stderr")"
fi

# 3c. Clean tree + delete-branch=true + fork open PR -> ignores fork PR
new_case detached
printf '[%s]\n' "$(pr_json 99 "auto/update" "main" "Fork PR" "Body" "" "fork-user/repo" "example/repo")" > "$FIX/pulls.json"
run_open_pr INPUT_DELETE_BRANCH="true"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(gh_call_count "$GHLOG" "api pulls")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && [ -z "$(read_out "$OUT_FILE" pull-request-number)" ] \
  && [ -z "$(read_out "$OUT_FILE" pull-request-url)" ]; then
  ok "clean tree + delete-branch=true ignores fork PR"
else
  bad "delete-branch ignores fork PR" "rc=$RUN_RC close=$(gh_call_count "$GHLOG" "pr close") op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 3d. Clean tree + delete-branch=true + branch-suffix=timestamp -> does not close PR
new_case detached
printf '[%s]\n' "$(pr_json 42 "auto/update" "main" "Stale PR" "Body" "")" > "$FIX/pulls.json"
run_open_pr INPUT_DELETE_BRANCH="true" INPUT_BRANCH_SUFFIX="timestamp"
ts_branch="$(read_out "$OUT_FILE" branch)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(gh_call_count "$GHLOG" "api pulls")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && printf '%s\n' "$ts_branch" | grep -qE '^auto/update-[0-9]{10,}$'; then
  ok "clean tree + delete-branch=true + branch-suffix=timestamp skips close"
else
  bad "delete-branch timestamp skip" "rc=$RUN_RC gh=$(gh_call_count "$GHLOG" "") branch='$ts_branch' stderr=$(cat "$T/stderr")"
fi

# 3e (F2). Clean tree + delete-branch=true + open PR #42 + HEAD != origin/main -> skips close with warning
new_case detached
adv_only="$T/adv-f2"
git_isolated clone -q "file://$ORIGIN" "$adv_only" 2>/dev/null
printf 'remote-main-moved\n' > "$adv_only/outside/tracked.txt"
git_isolated -C "$adv_only" add -A
git_isolated -C "$adv_only" \
  -c user.name="Main Author" \
  -c user.email="main@example.com" \
  -c commit.gpgsign=false \
  commit -q -m "advance origin main without updating repo"
git_isolated -C "$adv_only" push -q origin main
printf '[%s]\n' "$(pr_json 42 "auto/update" "main" "Stale PR" "Body" "")" > "$FIX/pulls.json"
run_open_pr INPUT_DELETE_BRANCH="true"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && grep -F -q "skipping delete-branch close for PR #42" "$T/stderr" \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "42" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-url)" = "https://github.com/example/repo/pull/42" ]; then
  ok "F2: clean tree + delete-branch=true skips close when HEAD != origin/main and preserves PR outputs"
else
  bad "F2 delete-branch HEAD != origin/main" "rc=$RUN_RC close=$(gh_call_count "$GHLOG" "pr close") op=$(read_out "$OUT_FILE" pull-request-operation) num=$(read_out "$OUT_FILE" pull-request-number) url=$(read_out "$OUT_FILE" pull-request-url) stderr=$(cat "$T/stderr")"
fi

# 3f (F2). Clean tree + delete-branch=true + open PR #42 + base absent on origin -> fails closed
new_case detached
printf '[%s]\n' "$(pr_json 42 "auto/update" "missing-base" "Stale PR" "Body" "")" > "$FIX/pulls.json"
run_open_pr INPUT_DELETE_BRANCH="true" INPUT_BASE="missing-base"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "F2: clean tree + delete-branch=true fails closed when base branch is absent on origin"
else
  bad "F2 delete-branch missing base" "rc=$RUN_RC close=$(gh_call_count "$GHLOG" "pr close") out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
fi

# ===========================================================================
# 4. Create PR flow (detached HEAD, ephemeral auth, labels, body-file, fallback, timestamp)
# ===========================================================================
section "4. Create PR flow (detached HEAD, ephemeral auth, labels, body-file, fallback, timestamp)"

# 4a. Detached HEAD create + author isolation + ephemeral auth + no token persistence + draft + labels
new_case detached
printf 'created-content\n' > "$REPO/docs/edit.txt"
git_isolated -C "$REPO" config http.https://github.com/.extraheader "AUTHORIZATION: basic stale"
TEST_TOKEN="ghs_ephemeral_secret_98765"
EXPECTED_BODY=$'Line 1: summary\n\n- item with `backticks` and $VAR\n- second item'
EXPECTED_LABELS=$'automation\n  security  \nautomation\n\nchore'
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  GIT_AUTHOR_NAME="Ambient Wrong" \
  GIT_AUTHOR_EMAIL="ambient@wrong.example" \
  GIT_COMMITTER_NAME="Ambient Committer" \
  GIT_COMMITTER_EMAIL="committer@wrong.example" \
  INPUT_TOKEN="$TEST_TOKEN" \
  INPUT_BRANCH="auto/create" \
  INPUT_COMMIT_MESSAGE="feat: detached create" \
  INPUT_TITLE="feat: detached create PR" \
  INPUT_BODY="$EXPECTED_BODY" \
  INPUT_LABELS="$EXPECTED_LABELS" \
  INPUT_DRAFT="true" \
  INPUT_AUTHOR_NAME="Release Bot" \
  INPUT_AUTHOR_EMAIL="release-bot@example.com"

pushed_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/create 2>/dev/null || true)"
author_ident="$(git_isolated --git-dir="$ORIGIN" show -s --format='%an <%ae>|%cn <%ce>|%s' "$pushed_oid" 2>/dev/null || true)"
pushed_file="$(git_isolated --git-dir="$ORIGIN" show "${pushed_oid}:docs/edit.txt" 2>/dev/null || true)"
token_leaked=0
if grep -F -q -- "$TEST_TOKEN" "$REPO/.git/config" 2>/dev/null; then
  token_leaked=1
fi
if [ -f "$HOME_DIR/.gitconfig" ] && grep -F -q -- "$TEST_TOKEN" "$HOME_DIR/.gitconfig" 2>/dev/null; then
  token_leaked=1
fi

ephemeral_auth_ok=0
if [ -f "$T/git-args.jsonl" ] && python3 -I - "$T/git-args.jsonl" <<'PY'
import json, sys
pushes = [json.loads(l)["argv"] for l in open(sys.argv[1], encoding="utf-8") if json.loads(l)["subcmd"] == "push"]
assert len(pushes) == 1, pushes
p = pushes[0]
c_vals = [p[i + 1] for i in range(len(p) - 1) if p[i] == "-c"]
assert "http.https://github.com/.extraheader=" in c_vals, c_vals
assert "credential.helper=" in c_vals, c_vals
assert "credential.helper=!gh auth git-credential" in c_vals, c_vals
assert c_vals.index("credential.helper=") < c_vals.index("credential.helper=!gh auth git-credential"), c_vals
PY
then
  ephemeral_auth_ok=1
fi

# Exercise git's credential-helper boundary against the fake gh auth git-credential shim.
cred_out="$(
  printf 'protocol=https\nhost=github.com\n\n' | \
  PATH="$WORKDIR/bin:$PATH" GH_TOKEN="$TEST_TOKEN" GH_FIXTURE="$FIX" GH_LOG_DIR="$GHLOG" \
    git_isolated -c 'credential.helper=' -c 'credential.helper=!gh auth git-credential' credential fill 2>/dev/null || true
)"
cred_proto_ok=0
if printf '%s\n' "$cred_out" | grep -F -q "password=${TEST_TOKEN}" \
  && [ "$(gh_call_count "$GHLOG" "auth git-credential")" = "1" ]; then
  cred_proto_ok=1
fi

create_and_labels_ok=0
if [ -f "$GHLOG/calls.jsonl" ] && [ -f "$GHLOG/create-body.txt" ] && [ -f "$GHLOG/api-input.json" ] \
  && EXPECTED_BODY="$EXPECTED_BODY" TEST_TOKEN="$TEST_TOKEN" python3 -I - "$GHLOG/calls.jsonl" "$GHLOG/create-body.txt" "$GHLOG/api-input.json" <<'PY'
import json, os, sys

records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
for rec in records:
    assert rec["gh_token"] == os.environ["TEST_TOKEN"], rec
    if rec["argv"][:2] != ["auth", "git-credential"]:
        assert rec["git_terminal_prompt"] == "0", rec
        assert rec["gh_repo"] == "example/repo", rec

creates = [r["argv"] for r in records if r["argv"][:2] == ["pr", "create"]]
assert len(creates) == 1, creates
c = creates[0]
assert "--base" in c and c[c.index("--base") + 1] == "main", c
assert "--head" in c and c[c.index("--head") + 1] == "auto/create", c
assert "--title" in c and c[c.index("--title") + 1] == "feat: detached create PR", c
assert "--body-file" in c, c
assert "--draft" in c, c

body = open(sys.argv[2], encoding="utf-8").read()
assert body == os.environ["EXPECTED_BODY"], (body, os.environ["EXPECTED_BODY"])

apis = [r["argv"] for r in records if r["argv"][:1] == ["api"] and "POST" in r["argv"]]
assert len(apis) == 1, apis
a = apis[0]
assert "--method" in a and a[a.index("--method") + 1] == "POST", a
assert "repos/example/repo/issues/101/labels" in a, a
assert "--input" in a, a

payload = json.load(open(sys.argv[3], encoding="utf-8"))
assert payload == {"labels": ["automation", "security", "chore"]}, payload
PY
then
  create_and_labels_ok=1
fi

if [ "$RUN_RC" -eq 0 ] \
  && [ -n "$pushed_oid" ] \
  && [ "$author_ident" = "Release Bot <release-bot@example.com>|Release Bot <release-bot@example.com>|feat: detached create" ] \
  && [ "$pushed_file" = "created-content" ] \
  && [ "$token_leaked" -eq 0 ] \
  && [ "$ephemeral_auth_ok" -eq 1 ] \
  && [ "$cred_proto_ok" -eq 1 ] \
  && [ "$create_and_labels_ok" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "101" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-url)" = "https://github.com/example/repo/pull/101" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ] \
  && [ "$(read_out "$OUT_FILE" branch)" = "auto/create" ]; then
  ok "detached HEAD create: author override, ephemeral auth, no token leak, draft, exact body, deduped REST labels, outputs"
else
  bad "detached HEAD create" "rc=$RUN_RC oid=$pushed_oid ident='$author_ident' leaked=$token_leaked auth=$ephemeral_auth_ok cred=$cred_proto_ok calls_ok=$create_and_labels_ok stderr=$(cat "$T/stderr")"
fi

# 4b. body-file + gh pr view -- "$PR_URL" fallback when URL doesn't end in digits + draft=false
new_case detached
printf 'body-file-change\n' > "$REPO/docs/edit.txt"
BODY_FILE="$T/custom-body.md"
# shellcheck disable=SC2016  # literal shell metacharacters tested for byte-for-byte preservation
printf '## Summary\n\nPreserves literal $HOME and `code`.\n' > "$BODY_FILE"
printf 'https://github.com/example/repo/pull/non-numeric-tail/files\n' > "$FIX/pr_create.url"
printf '{"number":77}\n' > "$FIX/pr_view.json"
run_open_pr \
  INPUT_BRANCH="auto/bodyfile" \
  INPUT_BODY="" \
  INPUT_BODY_FILE="$BODY_FILE" \
  INPUT_DRAFT="false"

fallback_ok=0
if [ -f "$GHLOG/calls.jsonl" ] && [ -f "$GHLOG/create-body.txt" ] \
  && cmp -s "$BODY_FILE" "$GHLOG/create-body.txt" \
  && python3 -I - "$GHLOG/calls.jsonl" <<'PY'
import json, sys
calls = [json.loads(line)["argv"] for line in open(sys.argv[1], encoding="utf-8")]
creates = [a for a in calls if a[:2] == ["pr", "create"]]
views = [a for a in calls if a[:2] == ["pr", "view"]]
assert len(creates) == 1 and "--draft" not in creates[0], creates
assert len(views) == 1, views
assert views[0] == [
    "pr", "view", "--json", "number", "--jq", ".number", "--",
    "https://github.com/example/repo/pull/non-numeric-tail/files",
], views[0]
PY
then
  fallback_ok=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$fallback_ok" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "77" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-url)" = "https://github.com/example/repo/pull/non-numeric-tail/files" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "body-file preserved byte-for-byte, no --draft when false, gh pr view -- fallback extracts number"
else
  bad "body-file + pr view fallback" "rc=$RUN_RC fallback_ok=$fallback_ok num=$(read_out "$OUT_FILE" pull-request-number) stderr=$(cat "$T/stderr")"
fi

# 4c. branch-suffix=timestamp
new_case detached
printf 'timestamp-change\n' > "$REPO/docs/edit.txt"
run_open_pr \
  INPUT_BRANCH="chore/sync" \
  INPUT_BRANCH_SUFFIX="timestamp"
emitted_branch="$(read_out "$OUT_FILE" branch)"
ts_head_ok=0
if [ -f "$GHLOG/calls.jsonl" ] && EMITTED="$emitted_branch" python3 -I - "$GHLOG/calls.jsonl" <<'PY'
import json, os, sys
calls = [json.loads(line)["argv"] for line in open(sys.argv[1], encoding="utf-8")]
creates = [a for a in calls if a[:2] == ["pr", "create"]]
assert len(creates) == 1 and creates[0][creates[0].index("--head") + 1] == os.environ["EMITTED"], creates
PY
then
  ts_head_ok=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && printf '%s\n' "$emitted_branch" | grep -qE '^chore/sync-[0-9]{10,}$' \
  && git_isolated --git-dir="$ORIGIN" rev-parse --verify "refs/heads/$emitted_branch" >/dev/null 2>&1 \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify "refs/heads/chore/sync" >/dev/null 2>&1 \
  && [ "$ts_head_ok" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "branch-suffix=timestamp pushes and emits <branch>-<epoch>"
else
  bad "branch-suffix=timestamp" "rc=$RUN_RC branch='$emitted_branch' head_ok=$ts_head_ok stderr=$(cat "$T/stderr")"
fi

# ===========================================================================
# 5. Scoped add-paths (additions, modifications, deletions, untracked isolation, tab trimming)
# ===========================================================================
section "5. Scoped add-paths (additions, modifications, deletions, untracked isolation, tab trimming)"

# 5a. Directory scope
new_case detached
printf 'added-in-docs\n' > "$REPO/docs/added.txt"
printf 'edit-v2\n' > "$REPO/docs/edit.txt"
rm -f "$REPO/docs/remove.txt"
printf 'outside-dirty\n' > "$REPO/outside/tracked.txt"
printf 'outside-untracked\n' > "$REPO/outside/untracked.txt"
run_open_pr INPUT_BRANCH="auto/docs-dir" INPUT_ADD_PATHS="docs"

scoped_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/docs-dir 2>/dev/null || true)"
added_ok=0
[ "$(git_isolated --git-dir="$ORIGIN" show "${scoped_oid}:docs/added.txt" 2>/dev/null || true)" = "added-in-docs" ] && added_ok=1
edited_ok=0
[ "$(git_isolated --git-dir="$ORIGIN" show "${scoped_oid}:docs/edit.txt" 2>/dev/null || true)" = "edit-v2" ] && edited_ok=1
deleted_ok=0
! git_isolated --git-dir="$ORIGIN" cat-file -e "${scoped_oid}:docs/remove.txt" 2>/dev/null && deleted_ok=1
outside_tracked_ok=0
[ "$(git_isolated --git-dir="$ORIGIN" show "${scoped_oid}:outside/tracked.txt" 2>/dev/null || true)" = "outside-v1" ] && outside_tracked_ok=1
outside_untracked_absent=0
! git_isolated --git-dir="$ORIGIN" cat-file -e "${scoped_oid}:outside/untracked.txt" 2>/dev/null && outside_untracked_absent=1
worktree_preserved=0
if [ "$(cat "$REPO/outside/tracked.txt")" = "outside-dirty" ] \
  && [ -f "$REPO/outside/untracked.txt" ] \
  && git_isolated -C "$REPO" status --porcelain | grep -q '^ M outside/tracked.txt$' \
  && git_isolated -C "$REPO" status --porcelain | grep -q '^?? outside/untracked.txt$'; then
  worktree_preserved=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$added_ok" -eq 1 ] && [ "$edited_ok" -eq 1 ] && [ "$deleted_ok" -eq 1 ] \
  && [ "$outside_tracked_ok" -eq 1 ] && [ "$outside_untracked_absent" -eq 1 ] \
  && [ "$worktree_preserved" -eq 1 ]; then
  ok "directory add-paths commits add/mod/del inside scope and leaves outside edits/untracked untouched"
else
  bad "directory add-paths" "rc=$RUN_RC add=$added_ok mod=$edited_ok del=$deleted_ok out_t=$outside_tracked_ok out_u=$outside_untracked_absent wt=$worktree_preserved stderr=$(cat "$T/stderr")"
fi

# 5b. Explicit file paths with tab/space padding (V2b positive) commit edit + delete only
new_case detached
printf 'added-ignored\n' > "$REPO/docs/added.txt"
printf 'edit-file-v2\n' > "$REPO/docs/edit.txt"
rm -f "$REPO/docs/remove.txt"
printf 'outside-dirty\n' > "$REPO/outside/tracked.txt"
run_open_pr INPUT_BRANCH="auto/docs-files" INPUT_ADD_PATHS=$'\tdocs/edit.txt\t\n  \n\t docs/remove.txt '

file_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/docs-files 2>/dev/null || true)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${file_oid}:docs/edit.txt" 2>/dev/null || true)" = "edit-file-v2" ] \
  && ! git_isolated --git-dir="$ORIGIN" cat-file -e "${file_oid}:docs/remove.txt" 2>/dev/null \
  && ! git_isolated --git-dir="$ORIGIN" cat-file -e "${file_oid}:docs/added.txt" 2>/dev/null \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${file_oid}:outside/tracked.txt" 2>/dev/null || true)" = "outside-v1" ]; then
  ok "tab-padded file-level add-paths commits named edit and deletion while ignoring sibling/outside changes (V2b)"
else
  bad "tab-padded file-level add-paths" "rc=$RUN_RC oid=$file_oid stderr=$(cat "$T/stderr")"
fi

# 5c. Changes only outside add-paths -> no-op
new_case detached
printf 'outside-only\n' > "$REPO/outside/tracked.txt"
printf 'outside-new\n' > "$REPO/outside/untracked.txt"
run_open_pr INPUT_BRANCH="auto/docs-noop" INPUT_ADD_PATHS="docs"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/docs-noop >/dev/null 2>&1 \
  && [ "$(gh_call_count "$GHLOG" "")" = "0" ]; then
  ok "changes exclusively outside add-paths produce no-op"
else
  bad "out-of-scope no-op" "rc=$RUN_RC op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 5d (F5). add-paths absent on disk and in HEAD -> exits 0, operation=none, stderr warning
new_case detached
run_open_pr INPUT_BRANCH="auto/f5-missing" INPUT_ADD_PATHS="generated/"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && grep -F -q "skipping: generated/" "$T/stderr" \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f5-missing >/dev/null 2>&1 \
  && [ "$(gh_call_count "$GHLOG" "")" = "0" ]; then
  ok "F5: missing add-paths (absent on disk and HEAD) warns and exits 0 with operation=none"
else
  bad "F5 missing add-paths" "rc=$RUN_RC op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 5e (F5 + R2-F1 + R3-F4). add-paths absent everywhere + delete-branch=true + open PR -> deletes remote ref, PATCHes closed, comments
new_case detached
f5_remote_oid="$(seed_remote_branch "auto/f5-close" "generated/out.txt" $'old-gen\n')"
printf '[%s]\n' "$(pr_json 42 "auto/f5-close" "main" "Stale generated PR" "Body" "" "example/repo" "example/repo" "open" "$f5_remote_oid")" > "$FIX/pulls.json"
run_open_pr INPUT_BRANCH="auto/f5-close" INPUT_ADD_PATHS="generated/" INPUT_DELETE_BRANCH="true"
if [ "$RUN_RC" -eq 0 ] \
  && grep -F -q "skipping: generated/" "$T/stderr" \
  && [ "$(gh_call_count "$GHLOG" "api pr-patch")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr comment")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f5-close >/dev/null 2>&1 \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "closed" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "42" ]; then
  ok "F5/R2-F1/R3-F4: missing add-paths + delete-branch=true deletes remote ref, PATCHes PR closed, and comments"
else
  bad "F5 missing add-paths delete-branch close" "rc=$RUN_RC patch=$(gh_call_count "$GHLOG" "api pr-patch") op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 5f (F5). Mixed add-paths (one absent, one modified) -> warns on absent, commits modified, creates PR
new_case detached
printf 'mixed-f5-edit\n' > "$REPO/docs/edit.txt"
run_open_pr INPUT_BRANCH="auto/f5-mixed" INPUT_ADD_PATHS=$'generated/\ndocs/edit.txt'
mixed_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f5-mixed 2>/dev/null || true)"
if [ "$RUN_RC" -eq 0 ] \
  && grep -F -q "skipping: generated/" "$T/stderr" \
  && [ -n "$mixed_oid" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${mixed_oid}:docs/edit.txt" 2>/dev/null || true)" = "mixed-f5-edit" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "1" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "F5: mixed add-paths warns on absent entry and commits/pushes valid entry"
else
  bad "F5 mixed add-paths" "rc=$RUN_RC oid=$mixed_oid op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 5g (F5). Tracked directory completely deleted from disk + add-paths: docs/ -> stages all deletions
new_case detached
rm -rf -- "$REPO/docs"
run_open_pr INPUT_BRANCH="auto/f5-del-dir" INPUT_ADD_PATHS="docs/"
del_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f5-del-dir 2>/dev/null || true)"
if [ "$RUN_RC" -eq 0 ] \
  && [ -n "$del_oid" ] \
  && ! git_isolated --git-dir="$ORIGIN" cat-file -e "${del_oid}:docs/keep.txt" 2>/dev/null \
  && ! git_isolated --git-dir="$ORIGIN" cat-file -e "${del_oid}:docs/edit.txt" 2>/dev/null \
  && ! git_isolated --git-dir="$ORIGIN" cat-file -e "${del_oid}:docs/remove.txt" 2>/dev/null \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${del_oid}:outside/tracked.txt" 2>/dev/null || true)" = "outside-v1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "1" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "F5: completely deleted tracked directory under add-paths stages all deletions and creates PR"
else
  bad "F5 deleted tracked dir" "rc=$RUN_RC oid=$del_oid op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 5h (F5). Explicitly .gitignored path in add-paths -> fails loudly non-zero (never silently skipped)
new_case detached
advance_origin_main ".gitignore" $'ignored/\n' "add gitignore" >/dev/null
mkdir -p "$REPO/ignored"
printf 'ignored-payload\n' > "$REPO/ignored/x.txt"
run_open_pr INPUT_BRANCH="auto/f5-ignored" INPUT_ADD_PATHS="ignored/x.txt"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$(gh_call_count "$GHLOG" "")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "F5: explicitly .gitignored add-paths entry fails non-zero instead of silently skipping"
else
  bad "F5 ignored add-paths" "rc=$RUN_RC gh=$(gh_call_count "$GHLOG" "") out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
fi

# ===========================================================================
# 6. Idempotent update & redundant-push avoidance
# ===========================================================================
section "6. Idempotent update and redundant-push avoidance"

# 6a. Whole-tree unchanged + CRLF body match + case-insensitive label match -> skip push/edit/labels
new_case detached
old_oid="$(seed_remote_branch "auto/idemp" "docs/edit.txt" $'v2-same\n')"
printf 'v2-same\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 55 "auto/idemp" "main" "Auto sync" $'Line 1\r\nLine 2' "Automation,Security")" > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/idemp" \
  INPUT_TITLE="Auto sync" \
  INPUT_BODY=$'Line 1\nLine 2' \
  INPUT_LABELS=$'automation\nsecurity'
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/idemp)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" = "$new_oid" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "api labels")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "55" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-url)" = "https://github.com/example/repo/pull/55" ]; then
  ok "idempotent whole-tree (CRLF body + case-insensitive labels) skips push, edit, and labels -> operation=none"
else
  bad "idempotent whole-tree" "rc=$RUN_RC oid_same=$([ "$old_oid" = "$new_oid" ] && echo yes || echo no) edit=$(gh_call_count "$GHLOG" "pr edit") labels=$(gh_call_count "$GHLOG" "api labels") op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6b. Path-scoped add-paths unchanged EVEN WHEN main advanced with an unrelated commit
new_case detached
old_oid="$(seed_remote_branch "auto/docs-idemp" "docs/edit.txt" $'gen-v2\n')"
advance_origin_main "outside/tracked.txt" $'main-advanced\n' "advance main outside docs" >/dev/null
printf 'gen-v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 56 "auto/docs-idemp" "main" "Docs sync" $'Docs body\r\n' "Docs")" > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/docs-idemp" \
  INPUT_ADD_PATHS="docs" \
  INPUT_TITLE="Docs sync" \
  INPUT_BODY=$'Docs body\n' \
  INPUT_LABELS="docs"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/docs-idemp)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" = "$new_oid" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "api labels")" = "0" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "56" ]; then
  ok "idempotent add-paths skips push even after main advances with unrelated commit"
else
  bad "idempotent add-paths after main advance" "rc=$RUN_RC oid_same=$([ "$old_oid" = "$new_oid" ] && echo yes || echo no) op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6b2 (R2-F3). Scoped add-paths + in-scope base change (conflict) on shallow --depth=1 checkout -> rebases & pushes onto main@2
new_case detached
old_oid="$(seed_remote_branch "auto/r2f3-scoped" "docs/edit.txt" $'v2\n')"
main2_oid="$(advance_origin_main "docs/edit.txt" $'v1.5\n' "main edits docs/edit.txt")"
shallow_repo="$T/shallow-repo"
git_isolated clone -q --depth=1 --branch main "file://$ORIGIN" "$shallow_repo" 2>/dev/null
git_isolated -C "$shallow_repo" checkout -q --detach HEAD
REPO="$shallow_repo"
is_shallow="$(git_isolated -C "$REPO" rev-parse --is-shallow-repository)"
printf 'v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 85 "auto/r2f3-scoped" "main" "Scoped rebase" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="auto/r2f3-scoped" \
  INPUT_ADD_PATHS="docs/edit.txt" \
  INPUT_TITLE="Scoped rebase" \
  INPUT_BODY="Body"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/r2f3-scoped)"
new_parent="$(git_isolated --git-dir="$ORIGIN" rev-parse "${new_oid}^")"
lease_ok=0
push_used_lease "$T/git-args.jsonl" "auto/r2f3-scoped" "$old_oid" && lease_ok=1
if [ "$RUN_RC" -eq 0 ] \
  && [ "$is_shallow" = "true" ] \
  && [ "$old_oid" != "$new_oid" ] \
  && [ "$lease_ok" -eq 1 ] \
  && [ "$new_parent" = "$main2_oid" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${new_oid}:docs/edit.txt")" = "v2" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "R2-F3: scoped add-paths rebases and pushes onto main@2 when main modifies in-scope file (shallow --depth=1 checkout)"
else
  bad "R2-F3 scoped rebase" "rc=$RUN_RC shallow=$is_shallow oid_changed=$([ "$old_oid" != "$new_oid" ] && echo yes || echo no) lease=$lease_ok parent_ok=$([ "$new_parent" = "$main2_oid" ] && echo yes || echo no) op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6b3 (R2-F3). Whole-tree tip matches, but main@2 modified in-scope file (REMOTE_OID^^{tree} != main@2^{tree}) -> rebases & pushes
new_case detached
old_oid="$(seed_remote_branch "auto/r2f3-whole" "docs/edit.txt" $'v2\n')"
main2_oid="$(advance_origin_main "docs/edit.txt" $'v1.5\n' "main edits docs/edit.txt")"
printf 'v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 86 "auto/r2f3-whole" "main" "Whole rebase" "Body" "")" > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/r2f3-whole" \
  INPUT_TITLE="Whole rebase" \
  INPUT_BODY="Body"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/r2f3-whole)"
new_parent="$(git_isolated --git-dir="$ORIGIN" rev-parse "${new_oid}^")"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" != "$new_oid" ] \
  && [ "$new_parent" = "$main2_oid" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${new_oid}:docs/edit.txt")" = "v2" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "R2-F3: whole-tree rebases and pushes onto main@2 when parent tree diverged despite matching tip tree"
else
  bad "R2-F3 whole-tree rebase" "rc=$RUN_RC oid_changed=$([ "$old_oid" != "$new_oid" ] && echo yes || echo no) parent_ok=$([ "$new_parent" = "$main2_oid" ] && echo yes || echo no) op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6b4 (R2-F3). Merge commit on remote PR branch whose tip tree matches -> forces clean single-parent rebase push
new_case detached
main1_oid="$(git_isolated -C "$REPO" rev-parse HEAD)"
merge_clone="$T/merge-seed"
git_isolated clone -q "file://$ORIGIN" "$merge_clone" 2>/dev/null
git_isolated -C "$merge_clone" checkout -q -b side-branch
printf 'side-only\n' > "$merge_clone/docs/edit.txt"
git_isolated -C "$merge_clone" add -A
git_isolated -C "$merge_clone" -c user.name="Seed" -c user.email="seed@example.com" -c commit.gpgsign=false commit -q -m "side commit"
side_oid="$(git_isolated -C "$merge_clone" rev-parse HEAD)"
git_isolated -C "$merge_clone" checkout -q main
printf 'v2\n' > "$merge_clone/docs/edit.txt"
git_isolated -C "$merge_clone" add -A
merge_tree="$(git_isolated -C "$merge_clone" write-tree)"
merge_oid="$(git_isolated -C "$merge_clone" -c user.name="Seed" -c user.email="seed@example.com" -c commit.gpgsign=false commit-tree "$merge_tree" -p "$main1_oid" -p "$side_oid" -m "synthetic merge commit")"
git_isolated -C "$merge_clone" push -q origin "${merge_oid}:refs/heads/auto/r2f3-merge"
had_second_parent=0
git_isolated --git-dir="$ORIGIN" rev-parse --verify "${merge_oid}^2" >/dev/null 2>&1 && had_second_parent=1
printf 'v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 87 "auto/r2f3-merge" "main" "Merge rebase" "Body" "")" > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/r2f3-merge" \
  INPUT_TITLE="Merge rebase" \
  INPUT_BODY="Body"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/r2f3-merge)"
new_parent="$(git_isolated --git-dir="$ORIGIN" rev-parse "${new_oid}^")"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$had_second_parent" -eq 1 ] \
  && [ "$merge_oid" != "$new_oid" ] \
  && ! git_isolated --git-dir="$ORIGIN" rev-parse --verify "${new_oid}^2" >/dev/null 2>&1 \
  && [ "$new_parent" = "$main1_oid" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "R2-F3: merge commit on remote PR branch triggers clean single-parent rebase push onto BASE_HEAD_OID"
else
  bad "R2-F3 merge commit rebase" "rc=$RUN_RC had_p2=$had_second_parent oid_changed=$([ "$merge_oid" != "$new_oid" ] && echo yes || echo no) parent_ok=$([ "$new_parent" = "$main1_oid" ] && echo yes || echo no) op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6b5 (R3-F2). Full (non-shallow) multi-commit clone stays non-shallow after updating remote PR branch
new_case detached
advance_origin_main "outside/tracked.txt" $'main-full-v2\n' "second main commit" >/dev/null
seed_remote_branch "auto/r3f2-full" "docs/edit.txt" $'full-v1\n' >/dev/null
printf 'full-v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 88 "auto/r3f2-full" "main" "Full clone PR" "Body" "")" > "$FIX/pulls.json"
before_shallow="$(git_isolated -C "$REPO" rev-parse --is-shallow-repository)"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="auto/r3f2-full" \
  INPUT_TITLE="Full clone PR" \
  INPUT_BODY="Body"
after_shallow="$(git_isolated -C "$REPO" rev-parse --is-shallow-repository)"
no_depth_fetch=0
if [ -f "$T/git-args.jsonl" ] && python3 -I - "$T/git-args.jsonl" <<'PY'
import json, sys
fetches = [json.loads(l)["argv"] for l in open(sys.argv[1], encoding="utf-8") if json.loads(l)["subcmd"] == "fetch"]
assert len(fetches) == 1 and not any(a.startswith("--depth") for a in fetches[0]), fetches
PY
then
  no_depth_fetch=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$before_shallow" = "false" ] \
  && [ "$after_shallow" = "false" ] \
  && [ "$no_depth_fetch" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "R3-F2: non-shallow full clone remains non-shallow after remote PR fetch/update"
else
  bad "R3-F2 non-shallow preserved" "rc=$RUN_RC before=$before_shallow after=$after_shallow no_depth=$no_depth_fetch stderr=$(cat "$T/stderr")"
fi

# 6c & 6d. Content unchanged, title or body changed -> skips push, runs gh pr edit, operation=updated
assert_metadata_only_update() {
  local label="$1"
  local new_title="$2"
  local new_body="$3"
  new_case detached
  local prev_oid after_oid edit_ok
  prev_oid="$(seed_remote_branch "auto/meta" "docs/edit.txt" $'v2-same\n')"
  printf 'v2-same\n' > "$REPO/docs/edit.txt"
  printf '[%s]\n' "$(pr_json 60 "auto/meta" "main" "Old title" "Old body" "automation")" > "$FIX/pulls.json"
  run_open_pr \
    INPUT_BRANCH="auto/meta" \
    INPUT_TITLE="$new_title" \
    INPUT_BODY="$new_body" \
    INPUT_LABELS="automation"
  after_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/meta)"
  edit_ok=0
  if [ -f "$GHLOG/calls.jsonl" ] && [ -f "$GHLOG/edit-body.txt" ] \
    && WANT_TITLE="$new_title" WANT_BODY="$new_body" python3 -I - "$GHLOG/calls.jsonl" "$GHLOG/edit-body.txt" <<'PY'
import json, os, sys
calls = [json.loads(line)["argv"] for line in open(sys.argv[1], encoding="utf-8")]
edits = [a for a in calls if a[:2] == ["pr", "edit"]]
assert len(edits) == 1, edits
e = edits[0]
assert e[2] == "60", e
assert e[e.index("--title") + 1] == os.environ["WANT_TITLE"], e
assert open(sys.argv[2], encoding="utf-8").read() == os.environ["WANT_BODY"]
PY
  then
    edit_ok=1
  fi
  if [ "$RUN_RC" -eq 0 ] \
    && [ "$prev_oid" = "$after_oid" ] \
    && [ "$edit_ok" -eq 1 ] \
    && [ "$(gh_call_count "$GHLOG" "api labels")" = "0" ] \
    && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
    ok "content unchanged, ${label} -> skips push, runs gh pr edit, operation=updated"
  else
    bad "metadata-only update (${label})" "rc=$RUN_RC oid_same=$([ "$prev_oid" = "$after_oid" ] && echo yes || echo no) edit_ok=$edit_ok op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
  fi
}

assert_metadata_only_update "title changed" "Updated title" "Old body"
assert_metadata_only_update "body changed" "Old title" "Updated body text"

# 6e. Content unchanged, title/body unchanged, new label added -> skips push & edit, posts labels
new_case detached
old_oid="$(seed_remote_branch "auto/label-only" "docs/edit.txt" $'v2-same\n')"
printf 'v2-same\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 61 "auto/label-only" "main" "Same title" "Same body" "Automation")" > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/label-only" \
  INPUT_TITLE="Same title" \
  INPUT_BODY="Same body" \
  INPUT_LABELS=$'automation\nneeds-triage'
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/label-only)"
label_payload_ok=0
if [ -f "$GHLOG/api-input.json" ] && python3 -I - "$GHLOG/api-input.json" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8")) == {"labels": ["automation", "needs-triage"]}
PY
then
  label_payload_ok=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" = "$new_oid" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "api labels")" = "1" ] \
  && [ "$label_payload_ok" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "content unchanged, new label added -> skips push/edit, posts labels, operation=updated"
else
  bad "label-only update" "rc=$RUN_RC oid_same=$([ "$old_oid" = "$new_oid" ] && echo yes || echo no) edit=$(gh_call_count "$GHLOG" "pr edit") labels=$(gh_call_count "$GHLOG" "api labels") payload_ok=$label_payload_ok op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6f. Scoped content changed + title changed -> pushes with --force-with-lease=<ref>:<old_oid> and updates metadata
new_case detached
old_oid="$(seed_remote_branch "auto/docs-upd" "docs/edit.txt" $'v2-old\n')"
printf 'v3-new\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 62 "auto/docs-upd" "main" "Old docs title" "Docs body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="auto/docs-upd" \
  INPUT_ADD_PATHS="docs" \
  INPUT_TITLE="New docs title" \
  INPUT_BODY="Docs body"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/docs-upd)"
lease_arg_ok=0
push_used_lease "$T/git-args.jsonl" "auto/docs-upd" "$old_oid" && lease_arg_ok=1
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" != "$new_oid" ] \
  && [ "$lease_arg_ok" -eq 1 ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${new_oid}:docs/edit.txt")" = "v3-new" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "1" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "scoped content changed pushes with --force-with-lease=ref:old_oid, updates PR metadata, operation=updated"
else
  bad "scoped content changed update" "rc=$RUN_RC oid_changed=$([ "$old_oid" != "$new_oid" ] && echo yes || echo no) lease_ok=$lease_arg_ok edit=$(gh_call_count "$GHLOG" "pr edit") op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6f2. Scoped content changed with unchanged metadata -> pushes with lease, skips pr edit/labels, emits updated
new_case detached
old_oid="$(seed_remote_branch "auto/docs-code-only" "docs/edit.txt" $'v2-old\n')"
printf 'v3-code-only\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 63 "auto/docs-code-only" "main" "Unchanged title" "Unchanged body" "docs")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="auto/docs-code-only" \
  INPUT_ADD_PATHS="docs" \
  INPUT_TITLE="Unchanged title" \
  INPUT_BODY="Unchanged body" \
  INPUT_LABELS="docs"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/docs-code-only)"
lease_arg_ok=0
push_used_lease "$T/git-args.jsonl" "auto/docs-code-only" "$old_oid" && lease_arg_ok=1
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" != "$new_oid" ] \
  && [ "$lease_arg_ok" -eq 1 ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${new_oid}:docs/edit.txt")" = "v3-code-only" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "api labels")" = "0" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "scoped content changed with unchanged metadata pushes with lease, skips edit/labels, operation=updated"
else
  bad "scoped content-only update" "rc=$RUN_RC oid_changed=$([ "$old_oid" != "$new_oid" ] && echo yes || echo no) lease_ok=$lease_arg_ok edit=$(gh_call_count "$GHLOG" "pr edit") op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 6g. Stale remote branch exists with NO open PR -> force-with-lease push + create new PR
new_case detached
old_oid="$(seed_remote_branch "auto/stale" "docs/edit.txt" $'stale-v2\n')"
main_tip="$(advance_origin_main "outside/tracked.txt" $'main-v2\n' "advance main")"
printf 'stale-v2\n' > "$REPO/docs/edit.txt"
printf '[]\n' > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="auto/stale" \
  INPUT_TITLE="Fresh PR on stale branch"
new_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/stale)"
new_parent="$(git_isolated --git-dir="$ORIGIN" rev-parse "${new_oid}^")"
stale_lease_ok=0
push_used_lease "$T/git-args.jsonl" "auto/stale" "$old_oid" && stale_lease_ok=1
if [ "$RUN_RC" -eq 0 ] \
  && [ "$old_oid" != "$new_oid" ] \
  && [ "$new_parent" = "$main_tip" ] \
  && [ "$stale_lease_ok" -eq 1 ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "1" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "stale remote branch with no open PR force-with-lease pushes on current main and creates PR"
else
  bad "stale remote branch no open PR" "rc=$RUN_RC parent_ok=$([ "$new_parent" = "$main_tip" ] && echo yes || echo no) lease_ok=$stale_lease_ok create=$(gh_call_count "$GHLOG" "pr create") op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# ===========================================================================
# 7. Security, exact ls-remote matching (V1), REST /pulls filtering (V3), and race guards
# ===========================================================================
section "7. Security, exact ls-remote matching (V1), REST /pulls filtering (V3), and race guards"

# 7a (V1a). Suffix-spoof remote ref refs/heads/evil/refs/heads/<branch> only -> creates clean new branch
new_case detached
spoof_oid="$(seed_remote_branch "evil/refs/heads/auto/v1-only" "docs/edit.txt" $'spoof-content\n')"
printf 'legit-content\n' > "$REPO/docs/edit.txt"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr INPUT_BRANCH="auto/v1-only"
spoof_after="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/evil/refs/heads/auto/v1-only)"
new_v1_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/v1-only 2>/dev/null || true)"
no_lease_used=0
if [ -f "$T/git-args.jsonl" ] && python3 -I - "$T/git-args.jsonl" <<'PY'
import json, sys
pushes = [json.loads(l)["argv"] for l in open(sys.argv[1], encoding="utf-8") if json.loads(l)["subcmd"] == "push"]
assert len(pushes) == 1, pushes
assert not any(a.startswith("--force-with-lease") for a in pushes[0]), pushes[0]
PY
then
  no_lease_used=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ -n "$new_v1_oid" ] \
  && [ "$spoof_oid" = "$spoof_after" ] \
  && [ "$no_lease_used" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "V1: suffix-spoof refs/heads/evil/refs/heads/<branch> ignored when exact branch absent"
else
  bad "V1 suffix-spoof only" "rc=$RUN_RC new_oid=$new_v1_oid spoof_intact=$([ "$spoof_oid" = "$spoof_after" ] && echo yes || echo no) no_lease=$no_lease_used stderr=$(cat "$T/stderr")"
fi

# 7b (V1b). Both spoof ref and real ref exist -> matches ONLY exact refs/heads/<branch> OID
new_case detached
spoof_oid="$(seed_remote_branch "evil/refs/heads/auto/v1-both" "docs/edit.txt" $'spoof-v9\n')"
real_oid="$(seed_remote_branch "auto/v1-both" "docs/edit.txt" $'real-v2\n')"
printf 'real-v3\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 65 "auto/v1-both" "main" "V1 both" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="auto/v1-both" \
  INPUT_TITLE="V1 both" \
  INPUT_BODY="Body"
spoof_after="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/evil/refs/heads/auto/v1-both)"
real_after="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/v1-both)"
lease_real_ok=0
push_used_lease "$T/git-args.jsonl" "auto/v1-both" "$real_oid" && lease_real_ok=1
if [ "$RUN_RC" -eq 0 ] \
  && [ "$spoof_oid" = "$spoof_after" ] \
  && [ "$real_oid" != "$real_after" ] \
  && [ "$lease_real_ok" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "V1: when spoof ref and real ref both exist, matches and leases ONLY exact refs/heads/<branch> OID"
else
  bad "V1 spoof + real both exist" "rc=$RUN_RC spoof_intact=$([ "$spoof_oid" = "$spoof_after" ] && echo yes || echo no) lease_real=$lease_real_ok stderr=$(cat "$T/stderr")"
fi

# 7b2 (R2-F4b). Branch name with regex/percent metacharacters resolves exact remote OID via ENVIRON["REF"]
new_case detached
special_branch="auto/a+b.c%20d"
real_oid="$(seed_remote_branch "$special_branch" "docs/edit.txt" $'special-v1\n')"
printf 'special-v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 66 "$special_branch" "main" "Special ref" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-args.jsonl" run_open_pr \
  INPUT_BRANCH="$special_branch" \
  INPUT_TITLE="Special ref" \
  INPUT_BODY="Body"
special_after="$(git_isolated --git-dir="$ORIGIN" rev-parse "refs/heads/${special_branch}")"
lease_special_ok=0
push_used_lease "$T/git-args.jsonl" "$special_branch" "$real_oid" && lease_special_ok=1
if [ "$RUN_RC" -eq 0 ] \
  && [ "$real_oid" != "$special_after" ] \
  && [ "$lease_special_ok" -eq 1 ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "R2-F4b: branch with special git-valid chars (${special_branch}) resolves exact OID via ENVIRON[\"REF\"]"
else
  bad "R2-F4b special branch" "rc=$RUN_RC lease=$lease_special_ok stderr=$(cat "$T/stderr")"
fi

# 7c (V3). Server-side head=<owner>:<branch> query + ignores cross-repo, deleted-fork, wrong head/base/state
new_case detached
printf 'same-repo-change\n' > "$REPO/docs/edit.txt"
{
  printf '['
  pr_json 99 "auto/v3-filter" "main" "Fork PR" "fork" "" "fork-user/repo" "example/repo" "open"
  printf ','
  pr_json 98 "auto/v3-filter" "main" "Deleted fork PR" "deleted" "" "NULL" "example/repo" "open"
  printf ','
  pr_json 97 "other/branch" "main" "Wrong head ref" "other" "" "example/repo" "example/repo" "open"
  printf ','
  pr_json 96 "auto/v3-filter" "develop" "Wrong base ref" "dev" "" "example/repo" "example/repo" "open"
  printf ','
  pr_json 95 "auto/v3-filter" "main" "Closed PR" "closed" "" "example/repo" "example/repo" "closed"
  printf ']\n'
} > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/v3-filter" \
  INPUT_TITLE="Same-repo PR" \
  INPUT_LABELS="automation"
pulls_query_ok=0
if [ -f "$GHLOG/calls.jsonl" ] && python3 -I - "$GHLOG/calls.jsonl" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
pulls = [r["argv"] for r in records if r["argv"][:4] == ["api", "--method", "GET", "repos/example/repo/pulls"]]
assert len(pulls) == 1, pulls
argv = pulls[0]
assert "state=open" in argv and "base=main" in argv and "head=example:auto/v3-filter" in argv and "per_page=100" in argv, argv
PY
then
  pulls_query_ok=1
fi
if [ "$RUN_RC" -eq 0 ] \
  && [ "$pulls_query_ok" -eq 1 ] \
  && git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/v3-filter >/dev/null 2>&1 \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "1" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "101" ] \
  && ! grep -E -q '/issues/(95|96|97|98|99)/' "$GHLOG/calls.jsonl"; then
  ok "V3: sends head=<owner>:<branch> and ignores fork, deleted-fork, wrong head/base, and closed PRs"
else
  bad "V3 pulls filtering" "rc=$RUN_RC query_ok=$pulls_query_ok create=$(gh_call_count "$GHLOG" "pr create") edit=$(gh_call_count "$GHLOG" "pr edit") stderr=$(cat "$T/stderr")"
fi

# 7d (V3). Mixed ignored PRs listed BEFORE valid same-repo PR -> selects ONLY same-repo PR #55
new_case detached
seed_remote_branch "auto/v3-mixed" "docs/edit.txt" $'v2-mixed\n' >/dev/null
printf 'v2-mixed\n' > "$REPO/docs/edit.txt"
{
  printf '['
  pr_json 99 "auto/v3-mixed" "main" "Fork PR" "fork" "" "fork-user/repo" "example/repo" "open"
  printf ','
  pr_json 98 "auto/v3-mixed" "main" "Deleted fork" "del" "" "NULL" "example/repo" "open"
  printf ','
  pr_json 55 "auto/v3-mixed" "main" "Old same-repo title" "Same body" "" "example/repo" "example/repo" "open"
  printf ']\n'
} > "$FIX/pulls.json"
run_open_pr \
  INPUT_BRANCH="auto/v3-mixed" \
  INPUT_TITLE="Updated same-repo title" \
  INPUT_BODY="Same body"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "1" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-number)" = "55" ] \
  && ! grep -E -q '"(98|99)"' "$GHLOG/calls.jsonl"; then
  ok "V3: mixed ignored + same-repo PR list selects same-repo PR #55 and never touches #98/#99"
else
  bad "V3 mixed PR list" "rc=$RUN_RC create=$(gh_call_count "$GHLOG" "pr create") edit=$(gh_call_count "$GHLOG" "pr edit") num=$(read_out "$OUT_FILE" pull-request-number) stderr=$(cat "$T/stderr")"
fi

# 7e (V3). Malformed REST /pulls JSON fails closed (non-zero, zero pushes/PR writes, empty GITHUB_OUTPUT)
assert_malformed_pulls_fails_closed() {
  local label="$1"
  local raw_payload="$2"
  local mode="${3:-dirty}"
  new_case detached
  if [ "$mode" = "dirty" ]; then
    printf 'change\n' > "$REPO/docs/edit.txt"
  fi
  printf '%s\n' "$raw_payload" > "$FIX/pulls.json"
  local refs_before refs_after
  refs_before="$(git_isolated --git-dir="$ORIGIN" for-each-ref --format='%(refname) %(objectname)')"
  if [ "$mode" = "close" ]; then
    run_open_pr INPUT_BRANCH="auto/bad-pulls" INPUT_DELETE_BRANCH="true"
  else
    run_open_pr INPUT_BRANCH="auto/bad-pulls"
  fi
  refs_after="$(git_isolated --git-dir="$ORIGIN" for-each-ref --format='%(refname) %(objectname)')"
  if [ "$RUN_RC" -ne 0 ] \
    && [ "$refs_before" = "$refs_after" ] \
    && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
    && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
    && [ "$(gh_call_count "$GHLOG" "pr close")" = "0" ] \
    && [ "$(gh_call_count "$GHLOG" "api labels")" = "0" ] \
    && [ ! -s "$OUT_FILE" ]; then
    ok "V3: fails closed on pulls API ${label}"
  else
    bad "V3 malformed pulls (${label})" "rc=$RUN_RC refs_same=$([ "$refs_before" = "$refs_after" ] && echo yes || echo no) out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
  fi
}

assert_malformed_pulls_fails_closed "non-list JSON object (Phase 5)" '{"number":42}' dirty
assert_malformed_pulls_fails_closed "non-dict entry in array (Phase 5)" '["not-an-object"]' dirty
assert_malformed_pulls_fails_closed "corrupt JSON (Phase 5)" '{not-valid-json' dirty
assert_malformed_pulls_fails_closed "non-http html_url javascript: (Phase 5)" '[{"number":42,"html_url":"javascript:alert(1)","state":"open","title":"t","body":"b","head":{"ref":"auto/bad-pulls","sha":"1111111111111111111111111111111111111111","repo":{"full_name":"example/repo"}},"base":{"ref":"main","repo":{"full_name":"example/repo"}},"labels":[]}]' dirty
assert_malformed_pulls_fails_closed "non-http html_url ftp:// (Phase 5)" '[{"number":42,"html_url":"ftp://example.com/pull/42","state":"open","title":"t","body":"b","head":{"ref":"auto/bad-pulls","sha":"1111111111111111111111111111111111111111","repo":{"full_name":"example/repo"}},"base":{"ref":"main","repo":{"full_name":"example/repo"}},"labels":[]}]' dirty
assert_malformed_pulls_fails_closed "invalid PR number (Phase 5)" '[{"number":"42","html_url":"https://github.com/example/repo/pull/42","state":"open","title":"t","body":"b","head":{"ref":"auto/bad-pulls","sha":"1111111111111111111111111111111111111111","repo":{"full_name":"example/repo"}},"base":{"ref":"main","repo":{"full_name":"example/repo"}},"labels":[]}]' dirty
assert_malformed_pulls_fails_closed "missing head.sha (R3-F4)" '[{"number":42,"html_url":"https://github.com/example/repo/pull/42","state":"open","title":"t","body":"b","head":{"ref":"auto/bad-pulls","repo":{"full_name":"example/repo"}},"base":{"ref":"main","repo":{"full_name":"example/repo"}},"labels":[]}]' dirty
assert_malformed_pulls_fails_closed "invalid head.sha (R3-F4)" '[{"number":42,"html_url":"https://github.com/example/repo/pull/42","state":"open","title":"t","body":"b","head":{"ref":"auto/bad-pulls","sha":"not-a-valid-sha","repo":{"full_name":"example/repo"}},"base":{"ref":"main","repo":{"full_name":"example/repo"}},"labels":[]}]' dirty
assert_malformed_pulls_fails_closed "invalid labels field (Phase 5)" '[{"number":42,"html_url":"https://github.com/example/repo/pull/42","state":"open","title":"t","body":"b","head":{"ref":"auto/bad-pulls","sha":"1111111111111111111111111111111111111111","repo":{"full_name":"example/repo"}},"base":{"ref":"main","repo":{"full_name":"example/repo"}},"labels":"bad"}]' dirty
assert_malformed_pulls_fails_closed "non-list JSON (Phase 3 delete-branch)" '{"number":42}' close

# 7e2 (R3-F3). Failing git ls-remote (exit 128) in Phase 5 fails closed on Bash 3.2
new_case detached
seed_remote_branch "auto/lsfail-p5" "docs/edit.txt" $'v1\n' >/dev/null
printf 'v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 48 "auto/lsfail-p5" "main" "ls-remote fail update" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_FAIL_SUBCMD="ls-remote" GIT_FAIL_RC="128" run_open_pr INPUT_BRANCH="auto/lsfail-p5"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "R3-F3: failing git ls-remote (exit 128) in Phase 5 update fails closed"
else
  bad "R3-F3 Phase 5 ls-remote fail" "rc=$RUN_RC create=$(gh_call_count "$GHLOG" "pr create") edit=$(gh_call_count "$GHLOG" "pr edit") stderr=$(cat "$T/stderr")"
fi

# Stage a concurrent remote commit ready to push during a race trigger.
prepare_race_pusher() {
  local branch="$1"
  local pusher="$T/race-pusher"
  git_isolated clone -q "file://$ORIGIN" "$pusher" 2>/dev/null
  git_isolated -C "$pusher" fetch -q origin "refs/heads/$branch"
  git_isolated -C "$pusher" checkout -q -b "$branch" FETCH_HEAD
  printf 'concurrent-winner\n' > "$pusher/docs/edit.txt"
  git_isolated -C "$pusher" add -A
  git_isolated -C "$pusher" \
    -c user.name="Concurrent Pusher" \
    -c user.email="concurrent@example.com" \
    -c commit.gpgsign=false \
    commit -q -m "concurrent remote update"
  RACE_PUSHER="$pusher"
  RACE_OID="$(git_isolated -C "$pusher" rev-parse HEAD)"
}

# 7f. Concurrent push race between ls-remote and fetch -> fails closed non-zero
new_case detached
seed_remote_branch "auto/race-fetch" "docs/edit.txt" $'v1-remote\n' >/dev/null
prepare_race_pusher "auto/race-fetch"
printf 'local-change\n' > "$REPO/docs/edit.txt"
USE_GIT_WRAPPER=1 \
  GIT_RACE_TRIGGER="ls-remote" \
  GIT_RACE_SENTINEL="$T/race-fired" \
  GIT_RACE_PUSHER="$RACE_PUSHER" \
  GIT_RACE_BRANCH="auto/race-fetch" \
  run_open_pr INPUT_BRANCH="auto/race-fetch"
final_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/race-fetch)"
if [ "$RUN_RC" -ne 0 ] \
  && grep -F -q "moved concurrently during fetch" "$T/stderr" \
  && [ "$final_oid" = "$RACE_OID" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "concurrent push between ls-remote and fetch fails closed without overwriting remote"
else
  bad "ls-remote/fetch race" "rc=$RUN_RC oid_kept=$([ "$final_oid" = "$RACE_OID" ] && echo yes || echo no) stderr=$(cat "$T/stderr")"
fi

# 7g. Concurrent push race between fetch and push (--force-with-lease mismatch) -> fails closed non-zero
new_case detached
seed_remote_branch "auto/race-lease" "docs/edit.txt" $'v1-remote\n' >/dev/null
prepare_race_pusher "auto/race-lease"
printf 'local-change\n' > "$REPO/docs/edit.txt"
USE_GIT_WRAPPER=1 \
  GIT_RACE_TRIGGER="fetch" \
  GIT_RACE_SENTINEL="$T/race-fired" \
  GIT_RACE_PUSHER="$RACE_PUSHER" \
  GIT_RACE_BRANCH="auto/race-lease" \
  run_open_pr INPUT_BRANCH="auto/race-lease"
final_oid="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/race-lease)"
if [ "$RUN_RC" -ne 0 ] \
  && [ "$final_oid" = "$RACE_OID" ] \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "0" ] \
  && [ "$(gh_call_count "$GHLOG" "pr edit")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "concurrent push between fetch and push fails closed via --force-with-lease"
else
  bad "force-with-lease race" "rc=$RUN_RC oid_kept=$([ "$final_oid" = "$RACE_OID" ] && echo yes || echo no) stderr=$(cat "$T/stderr")"
fi

# 7h. Works cleanly when GITHUB_OUTPUT is unset (create and no-op)
new_case detached
printf 'unset-output-change\n' > "$REPO/docs/edit.txt"
UNSET_GITHUB_OUTPUT=1 run_open_pr INPUT_BRANCH="auto/no-gh-output"
if [ "$RUN_RC" -eq 0 ] \
  && git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/no-gh-output >/dev/null 2>&1 \
  && [ "$(gh_call_count "$GHLOG" "pr create")" = "1" ]; then
  ok "create flow works cleanly when GITHUB_OUTPUT is unset"
else
  bad "unset GITHUB_OUTPUT create" "rc=$RUN_RC stderr=$(cat "$T/stderr")"
fi

new_case detached
UNSET_GITHUB_OUTPUT=1 run_open_pr INPUT_BRANCH="auto/no-gh-output-noop"
if [ "$RUN_RC" -eq 0 ] && [ "$(gh_call_count "$GHLOG" "")" = "0" ]; then
  ok "no-op flow works cleanly when GITHUB_OUTPUT is unset"
else
  bad "unset GITHUB_OUTPUT no-op" "rc=$RUN_RC stderr=$(cat "$T/stderr")"
fi

# ===========================================================================
# 8. Repository target resolution (O1 / F1: github.com-only fail-closed)
# ===========================================================================
section "8. Repository target resolution (O1/F1: github.com-only GH_REPO, origin URLs + upstream, GITHUB_REPOSITORY, fail-closed)"

# Exercise resolve_repo_target via clean tree + delete-branch=true (hits pulls API without git network).
assert_repo_resolved() {
  local label="$1"
  local origin_url="$2"
  local add_upstream="$3"
  local want_slug="$4"
  local want_owner="$5"
  local want_gh_repo="$6"
  shift 6
  new_case detached
  if [ -n "$origin_url" ]; then
    git_isolated -C "$REPO" remote set-url origin "$origin_url"
  fi
  if [ "$add_upstream" = "yes" ]; then
    git_isolated -C "$REPO" remote add upstream "https://github.com/upstream-org/upstream-repo.git"
  fi
  run_open_pr INPUT_DELETE_BRANCH="true" INPUT_BRANCH="auto/o1" "$@"
  local resolved_ok=0
  if [ -f "$GHLOG/calls.jsonl" ] \
    && WANT_SLUG="$want_slug" WANT_OWNER="$want_owner" WANT_GH_REPO="$want_gh_repo" \
      python3 -I - "$GHLOG/calls.jsonl" <<'PY'
import json, os, sys
recs = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8")]
pulls = [r for r in recs if r["argv"][:3] == ["api", "--method", "GET"]]
assert len(pulls) == 1, pulls
r = pulls[0]
assert r["argv"][3] == f"repos/{os.environ['WANT_SLUG']}/pulls", r["argv"]
assert f"head={os.environ['WANT_OWNER']}:auto/o1" in r["argv"], r["argv"]
assert r["gh_repo"] == os.environ["WANT_GH_REPO"], r["gh_repo"]
PY
  then
    resolved_ok=1
  fi
  if [ "$RUN_RC" -eq 0 ] && [ "$resolved_ok" -eq 1 ]; then
    ok "O1/F1: resolves ${label} -> slug=${want_slug}, GH_REPO=${want_gh_repo}"
  else
    bad "O1/F1 resolve (${label})" "rc=$RUN_RC resolved_ok=$resolved_ok stderr=$(cat "$T/stderr")"
  fi
}

assert_repo_resolved "GH_REPO owner/repo (local file:// origin)" "" yes \
  "custom-org/custom-repo" "custom-org" "custom-org/custom-repo" \
  GH_REPO="custom-org/custom-repo" GITHUB_REPOSITORY="ignored/env"
assert_repo_resolved "GH_REPO github.com/owner/repo normalized to owner/repo" "https://github.com/custom-org/custom-repo.git" yes \
  "custom-org/custom-repo" "custom-org" "custom-org/custom-repo" \
  GH_REPO="github.com/custom-org/custom-repo" GITHUB_REPOSITORY=""
assert_repo_resolved "GH_REPO matching origin case-insensitively (R2-F5)" "https://github.com/origin-org/origin-repo.git" yes \
  "Origin-Org/Origin-Repo" "Origin-Org" "Origin-Org/Origin-Repo" \
  GH_REPO="Origin-Org/Origin-Repo" GITHUB_REPOSITORY=""
assert_repo_resolved "origin https:// URL with upstream remote" "https://github.com/https-org/https-repo.git" yes \
  "https-org/https-repo" "https-org" "https-org/https-repo" \
  GITHUB_REPOSITORY=""
assert_repo_resolved "origin git@ SCP URL with upstream remote" "git@github.com:scp-org/scp-repo.git" yes \
  "scp-org/scp-repo" "scp-org" "scp-org/scp-repo" \
  GITHUB_REPOSITORY=""
assert_repo_resolved "origin userless SCP github.com:owner/repo (R2-F4a)" "github.com:scp-org/scp-repo.git" yes \
  "scp-org/scp-repo" "scp-org" "scp-org/scp-repo" \
  GITHUB_REPOSITORY=""
assert_repo_resolved "origin ssh://git@github.com:22 URL with upstream remote" "ssh://git@github.com:22/ssh-org/ssh-repo.git" yes \
  "ssh-org/ssh-repo" "ssh-org" "ssh-org/ssh-repo" \
  GITHUB_REPOSITORY=""
assert_repo_resolved "GITHUB_REPOSITORY fallback (file:// origin)" "" no \
  "fallback-org/fallback-repo" "fallback-org" "fallback-org/fallback-repo" \
  GITHUB_REPOSITORY="fallback-org/fallback-repo"

assert_repo_resolution_fails() {
  local label="$1"
  local origin_url="$2"
  shift 2
  new_case detached
  printf 'dirty\n' > "$REPO/docs/edit.txt"
  if [ -n "$origin_url" ]; then
    git_isolated -C "$REPO" remote set-url origin "$origin_url"
  fi
  local head_before head_after
  head_before="$(git_isolated -C "$REPO" rev-parse HEAD)"
  run_open_pr "$@"
  head_after="$(git_isolated -C "$REPO" rev-parse HEAD)"
  if [ "$RUN_RC" -ne 0 ] \
    && [ "$head_before" = "$head_after" ] \
    && [ "$(gh_call_count "$GHLOG" "")" = "0" ] \
    && [ ! -s "$OUT_FILE" ]; then
    ok "O1/F1: fails closed when ${label}"
  else
    bad "O1/F1 fail-closed (${label})" "rc=$RUN_RC gh=$(gh_call_count "$GHLOG" "") stderr=$(cat "$T/stderr")"
  fi
}

assert_repo_resolution_fails "no GH_REPO, file:// origin, and empty GITHUB_REPOSITORY" "" GITHUB_REPOSITORY=""
assert_repo_resolution_fails "invalid GH_REPO" "" GH_REPO="not-a-valid-slug"
assert_repo_resolution_fails "invalid GITHUB_REPOSITORY" "" GITHUB_REPOSITORY="../evil"
assert_repo_resolution_fails "malformed origin https:// URL" "https://github.com/only-one-segment" GITHUB_REPOSITORY=""
assert_repo_resolution_fails "non-github.com GH_REPO (ghe.example.com)" "" GH_REPO="ghe.example.com/ent-org/ent-repo"
assert_repo_resolution_fails "non-github.com origin https:// (even with GITHUB_REPOSITORY set)" "https://ghe.example.com/org/repo.git" GITHUB_REPOSITORY="example/repo"
assert_repo_resolution_fails "non-github.com origin ssh://" "ssh://git@ghe.example.com:2222/org/repo.git" GITHUB_REPOSITORY="example/repo"
assert_repo_resolution_fails "non-github.com origin git@ SCP" "git@ghe.example.com:org/repo.git" GITHUB_REPOSITORY="example/repo"
assert_repo_resolution_fails "non-github.com userless SCP origin (R2-F4a)" "ghe.example.com:org/repo.git" GITHUB_REPOSITORY="example/repo"
assert_repo_resolution_fails "GH_REPO disagrees with github.com origin (R2-F5)" "https://github.com/org/repo.git" GH_REPO="attacker/other"
assert_repo_resolution_fails "GH_REPO set while origin is non-github.com (R2-F5)" "https://ghe.example.com/org/repo.git" GH_REPO="org/repo"
assert_repo_resolution_fails "insecure origin http://github.com" "http://github.com/org/repo.git" GITHUB_REPOSITORY="example/repo"
assert_repo_resolution_fails "insecure origin git://github.com" "git://github.com/org/repo.git" GITHUB_REPOSITORY="example/repo"
assert_repo_resolution_fails "non-github.com GH_HOST" "" GH_HOST="ghe.example.com"
assert_repo_resolution_fails "non-github.com GITHUB_SERVER_URL" "" GITHUB_SERVER_URL="https://ghe.example.com"

# R2-F2 / R4-V1: remote.origin.pushurl, multi-URL origin, and url.*InsteadOf redirections fail closed
assert_pushurl_or_rewrite_fails() {
  local label="$1"
  shift
  new_case detached
  printf 'dirty\n' > "$REPO/docs/edit.txt"
  git_isolated -C "$REPO" remote set-url origin "https://github.com/org/repo.git"
  while [ "$#" -ge 2 ]; do
    git_isolated -C "$REPO" config --add "$1" "$2"
    shift 2
  done
  local head_before head_after staged_after
  head_before="$(git_isolated -C "$REPO" rev-parse HEAD)"
  run_open_pr GITHUB_REPOSITORY="org/repo"
  head_after="$(git_isolated -C "$REPO" rev-parse HEAD)"
  staged_after="$(git_isolated -C "$REPO" diff --cached --name-only)"
  if [ "$RUN_RC" -ne 0 ] \
    && [ "$head_before" = "$head_after" ] \
    && [ -z "$staged_after" ] \
    && [ "$(gh_call_count "$GHLOG" "")" = "0" ] \
    && [ ! -s "$OUT_FILE" ]; then
    ok "${label}"
  else
    bad "${label}" "rc=$RUN_RC staged='$staged_after' gh=$(gh_call_count "$GHLOG" "") stderr=$(cat "$T/stderr")"
  fi
}

assert_pushurl_or_rewrite_fails "R2-F2: fails closed when remote.origin.pushurl points to another github.com repo" \
  "remote.origin.pushurl" "https://github.com/attacker/other.git"
assert_pushurl_or_rewrite_fails "R2-F2: fails closed when remote.origin.pushurl points to non-github.com host" \
  "remote.origin.pushurl" "https://ghe.example.com/org/repo.git"
assert_pushurl_or_rewrite_fails "R2-F2: fails closed when url.*.pushInsteadOf redirects off github.com" \
  "url.https://evil.example.com/.pushInsteadOf" "https://github.com/"
assert_pushurl_or_rewrite_fails "R2-F2: fails closed when url.*.insteadOf redirects off github.com" \
  "url.https://evil.example.com/.insteadOf" "https://github.com/"
assert_pushurl_or_rewrite_fails "R4-V1: fails closed on multi-URL remote.origin.pushurl (valid first + second push URL)" \
  "remote.origin.pushurl" "https://github.com/org/repo.git" \
  "remote.origin.pushurl" "https://evil.example.com/org/repo.git"
assert_pushurl_or_rewrite_fails "R4-V1: fails closed on multi-URL remote.origin.url (valid first + second fetch URL)" \
  "remote.origin.url" "https://github.com/attacker/other.git"
assert_pushurl_or_rewrite_fails "R3-F1: fails closed on authority confusion (?@github.com)" \
  "remote.origin.pushurl" "https://evil.example.com?@github.com/org/repo.git"
assert_pushurl_or_rewrite_fails "R3-F1: fails closed on authority confusion (#@github.com)" \
  "remote.origin.pushurl" "https://evil.example.com#@github.com/org/repo.git"
assert_pushurl_or_rewrite_fails 'R3-F1: fails closed on authority confusion (\@github.com)' \
  "remote.origin.pushurl" 'https://evil.example.com\@github.com/org/repo.git'
assert_pushurl_or_rewrite_fails "R3-F1: fails closed on double-@ authority (user@a@github.com)" \
  "remote.origin.pushurl" "https://user@a@github.com/org/repo.git"

# ===========================================================================
# 9. Error-injection coverage (V4), invalid gh pr create output (O3), and SIGTERM cleanup (O2)
# ===========================================================================
section "9. Error-injection coverage (V4), invalid gh pr create output (O3), and SIGTERM cleanup (O2)"

assert_gh_error_fails_closed() {
  local label="$1"
  local fail_hook="$2"
  local mode="$3"
  shift 3
  new_case detached
  case "$mode" in
    create)
      printf 'err-change\n' > "$REPO/docs/edit.txt"
      ;;
    view)
      printf 'err-view\n' > "$REPO/docs/edit.txt"
      printf 'https://github.com/example/repo/pull/non-numeric/files\n' > "$FIX/pr_create.url"
      ;;
    edit)
      seed_remote_branch "auto/err" "docs/edit.txt" $'v2-same\n' >/dev/null
      printf 'v2-same\n' > "$REPO/docs/edit.txt"
      printf '[%s]\n' "$(pr_json 70 "auto/err" "main" "Old title" "Body" "")" > "$FIX/pulls.json"
      ;;
    close)
      printf '[%s]\n' "$(pr_json 71 "auto/err" "main" "Stale PR" "Body" "")" > "$FIX/pulls.json"
      ;;
    close-with-remote)
      local err_remote_oid
      err_remote_oid="$(seed_remote_branch "auto/err" "docs/edit.txt" $'v2-stale\n')"
      printf '[%s]\n' "$(pr_json 73 "auto/err" "main" "Stale PR" "Body" "" "example/repo" "example/repo" "open" "$err_remote_oid")" > "$FIX/pulls.json"
      ;;
    update-labels)
      seed_remote_branch "auto/err" "docs/edit.txt" $'v2-same\n' >/dev/null
      printf 'v2-same\n' > "$REPO/docs/edit.txt"
      printf '[%s]\n' "$(pr_json 72 "auto/err" "main" "Same title" "Body" "")" > "$FIX/pulls.json"
      ;;
  esac
  : > "$FIX/$fail_hook"
  run_open_pr INPUT_BRANCH="auto/err" "$@"
  if [ "$RUN_RC" -ne 0 ] && [ ! -s "$OUT_FILE" ]; then
    ok "V4: ${label} exits non-zero with zero GITHUB_OUTPUT writes"
  else
    bad "V4 error hook (${label})" "rc=$RUN_RC out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
  fi
}

assert_gh_error_fails_closed "pulls.fail (Phase 5)" "pulls.fail" create
assert_gh_error_fails_closed "pulls.fail (Phase 3 delete-branch)" "pulls.fail" close INPUT_DELETE_BRANCH="true"
assert_gh_error_fails_closed "pr_create.fail" "pr_create.fail" create
assert_gh_error_fails_closed "pr_view.fail" "pr_view.fail" view
assert_gh_error_fails_closed "pr_edit.fail" "pr_edit.fail" edit INPUT_TITLE="New title" INPUT_BODY="Body"
assert_gh_error_fails_closed "pr_close.fail" "pr_close.fail" close INPUT_DELETE_BRANCH="true"
assert_gh_error_fails_closed "pr_patch.fail (R3-F4)" "pr_patch.fail" close-with-remote INPUT_DELETE_BRANCH="true"
assert_gh_error_fails_closed "pr_comment.fail (R3-F4)" "pr_comment.fail" close-with-remote INPUT_DELETE_BRANCH="true"
assert_gh_error_fails_closed "labels_api.fail (on create)" "labels_api.fail" create INPUT_LABELS="automation"
assert_gh_error_fails_closed "labels_api.fail (on update)" "labels_api.fail" update-labels INPUT_TITLE="Same title" INPUT_BODY="Body" INPUT_LABELS="automation"

# O3: Empty / non-http gh pr create stdout & non-numeric gh pr view output fail closed
assert_bad_create_output_fails() {
  local label="$1"
  local create_out="$2"
  local view_json="${3-}"
  new_case detached
  printf 'bad-create-out\n' > "$REPO/docs/edit.txt"
  printf '%s' "$create_out" > "$FIX/pr_create.url"
  if [ -n "$view_json" ]; then
    printf '%s\n' "$view_json" > "$FIX/pr_view.json"
  fi
  run_open_pr INPUT_BRANCH="auto/bad-create"
  if [ "$RUN_RC" -ne 0 ] && [ ! -s "$OUT_FILE" ]; then
    ok "O3: rejects ${label} with non-zero exit and empty GITHUB_OUTPUT"
  else
    bad "O3 bad create output (${label})" "rc=$RUN_RC out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
  fi
}

assert_bad_create_output_fails "empty gh pr create stdout" ""
assert_bad_create_output_fails "whitespace-only gh pr create stdout" $'   \n\t\n'
assert_bad_create_output_fails "plain text gh pr create stdout" $'Created pull request #101\n'
assert_bad_create_output_fails "ftp:// gh pr create URL" $'ftp://example.com/pull/101\n'
assert_bad_create_output_fails "dash-leading gh pr create stdout" $'--help\n'
assert_bad_create_output_fails "non-numeric gh pr view fallback number" $'https://github.com/example/repo/pull/slug/files\n' '{"number":"not-a-number"}'

# O2: SIGTERM cleans up TMPDIR_RUN and exits 143
new_case detached
printf 'sigterm-change\n' > "$REPO/docs/edit.txt"
CUSTOM_TMP="$T/custom-tmp"
mkdir -p "$CUSTOM_TMP"
PID_FILE="$T/script.pid"
ln -s "$PID_FILE" "$FIX/pulls.sigterm_pid"
RECORD_SCRIPT_PID_FILE="$PID_FILE" run_open_pr \
  TMPDIR="$CUSTOM_TMP" \
  INPUT_BRANCH="auto/sigterm"
seen_tmpdir=""
if [ -f "$GHLOG/sigterm-tmpdir.txt" ]; then
  seen_tmpdir="$(head -n 1 "$GHLOG/sigterm-tmpdir.txt")"
fi
leftover_tmp="$(find "$CUSTOM_TMP" -maxdepth 1 -name 'open-pr.*' 2>/dev/null || true)"
if [ "$RUN_RC" -eq 143 ] \
  && [ -n "$seen_tmpdir" ] \
  && [ ! -e "$seen_tmpdir" ] \
  && [ -z "$leftover_tmp" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "O2: SIGTERM cleans up TMPDIR_RUN (${seen_tmpdir##*/}) and exits 143"
else
  bad "O2 SIGTERM cleanup" "rc=$RUN_RC seen='$seen_tmpdir' exists=$([ -n "$seen_tmpdir" ] && [ -e "$seen_tmpdir" ] && echo yes || echo no) leftover='$leftover_tmp' out='$(cat "$OUT_FILE")' stderr=$(cat "$T/stderr")"
fi

# ===========================================================================
# 10. Token scoping & hostile hooks/fsmonitor (F3) and attached-HEAD isolation (F4)
# ===========================================================================
section "10. Token scoping & hostile hooks/fsmonitor (F3) and attached-HEAD isolation (F4)"

# Helper to verify F3 invariants on recorded git + gh logs.
verify_f3_token_and_hook_invariants() {
  local git_log="$1"
  local gh_log="$2"
  local expected_tok="$3"
  local require_subcmds="$4"
  [ -f "$git_log" ] && [ -f "$gh_log" ] || return 1
  EXPECTED_TOK="$expected_tok" REQUIRE_SUBCMDS="$require_subcmds" \
    python3 -I - "$git_log" "$gh_log" <<'PY'
import json, os, sys

want_tok = os.environ["EXPECTED_TOK"]
req_subs = set(os.environ["REQUIRE_SUBCMDS"].split(","))
net_subs = {"ls-remote", "fetch", "push"}

git_recs = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8")]
gh_recs = [json.loads(l) for l in open(sys.argv[2], encoding="utf-8")]
assert git_recs and gh_recs, (len(git_recs), len(gh_recs))

seen_subs = set()
for rec in git_recs:
    sub = rec["subcmd"]
    argv = rec["argv"]
    seen_subs.add(sub)
    assert rec["input_token"] == "", f"INPUT_TOKEN leaked to git {sub}: {rec}"
    c_vals = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "-c"]
    assert "core.hooksPath=/dev/null" in c_vals, f"missing hooksPath=/dev/null on git {sub}: {argv}"
    assert "core.fsmonitor=false" in c_vals, f"missing fsmonitor=false on git {sub}: {argv}"
    if sub in net_subs:
        assert rec["gh_token"] == want_tok, f"expected GH_TOKEN on git_net {sub}: {rec}"
    else:
        assert rec["gh_token"] == "", f"GH_TOKEN leaked to local git {sub}: {rec}"
    if sub == "push":
        assert "--no-verify" in argv, f"push missing --no-verify: {argv}"

for rec in gh_recs:
    assert rec["input_token"] == "", f"INPUT_TOKEN leaked to gh: {rec}"
    assert rec["gh_token"] == want_tok, f"missing GH_TOKEN on gh: {rec}"

missing = req_subs - seen_subs
assert not missing, f"expected git subcommands not observed: {sorted(missing)} (seen: {sorted(seen_subs)})"
PY
}

# 10a (F3). Token scoping and hook/fsmonitor flags verified across full create + update runs
new_case detached
printf 'f3-create\n' > "$REPO/docs/edit.txt"
F3_TOKEN="ghs_f3_scoped_token_424242"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-create.jsonl" run_open_pr \
  INPUT_TOKEN="$F3_TOKEN" \
  INPUT_BRANCH="auto/f3-create" \
  INPUT_LABELS="automation"
if [ "$RUN_RC" -eq 0 ] \
  && verify_f3_token_and_hook_invariants \
    "$T/git-create.jsonl" \
    "$GHLOG/calls.jsonl" \
    "$F3_TOKEN" \
    "check-ref-format,remote,rev-parse,read-tree,add,diff-index,write-tree,commit-tree,ls-remote,push"; then
  ok "F3: create run scopes GH_TOKEN strictly to git_net/gh, strips INPUT_TOKEN, disables hooks/fsmonitor, uses --no-verify"
else
  bad "F3 create token/hook audit" "rc=$RUN_RC stderr=$(cat "$T/stderr")"
fi

new_case detached
seed_remote_branch "auto/f3-update" "docs/edit.txt" $'f3-v1\n' >/dev/null
rm -f "$REPO/docs/remove.txt"
printf 'f3-v2\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 80 "auto/f3-update" "main" "Old F3 title" "Body" "")" > "$FIX/pulls.json"
USE_GIT_WRAPPER=1 GIT_ARGS_LOG="$T/git-update.jsonl" run_open_pr \
  INPUT_TOKEN="$F3_TOKEN" \
  INPUT_BRANCH="auto/f3-update" \
  INPUT_ADD_PATHS=$'docs/edit.txt\ndocs/remove.txt' \
  INPUT_TITLE="New F3 title" \
  INPUT_BODY="Body" \
  INPUT_LABELS="automation"
if [ "$RUN_RC" -eq 0 ] \
  && verify_f3_token_and_hook_invariants \
    "$T/git-update.jsonl" \
    "$GHLOG/calls.jsonl" \
    "$F3_TOKEN" \
    "check-ref-format,remote,rev-parse,read-tree,ls-files,add,diff-index,write-tree,commit-tree,ls-remote,fetch,diff-tree,push"; then
  ok "F3: update run scopes GH_TOKEN strictly to git_net/gh (including ls-files/diff-tree/fetch), disables hooks/fsmonitor"
else
  bad "F3 update token/hook audit" "rc=$RUN_RC stderr=$(cat "$T/stderr")"
fi

# 10b (F3). End-to-end hostile repo: failing .git/hooks/*, custom core.hooksPath, and core.fsmonitor never execute
new_case attached
mkdir -p "$REPO/.git/hooks" "$T/custom-hooks"
for hook_pair in \
  "$REPO/.git/hooks/pre-commit:$T/marker-default-pre-commit" \
  "$REPO/.git/hooks/pre-push:$T/marker-default-pre-push" \
  "$T/custom-hooks/pre-commit:$T/marker-custom-pre-commit" \
  "$T/custom-hooks/pre-push:$T/marker-custom-pre-push" \
  "$T/evil-fsmonitor.sh:$T/marker-fsmonitor"; do
  hook_file="${hook_pair%%:*}"
  marker_file="${hook_pair#*:}"
  cat > "$hook_file" <<EOF
#!/usr/bin/env bash
printf 'triggered\n' > "$marker_file"
exit 99
EOF
  chmod +x "$hook_file"
done
git_isolated -C "$REPO" config core.hooksPath "$T/custom-hooks"
git_isolated -C "$REPO" config core.fsmonitor "$T/evil-fsmonitor.sh"
printf 'hostile-repo-change\n' > "$REPO/docs/edit.txt"
run_open_pr INPUT_BRANCH="auto/f3-hostile"
markers_found="$(find "$T" -maxdepth 1 -name 'marker-*' 2>/dev/null || true)"
if [ "$RUN_RC" -eq 0 ] \
  && [ -z "$markers_found" ] \
  && git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f3-hostile >/dev/null 2>&1 \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "F3: hostile repo hooks (.git/hooks, core.hooksPath) and core.fsmonitor never execute"
else
  bad "F3 hostile repo" "rc=$RUN_RC markers='$markers_found' stderr=$(cat "$T/stderr")"
fi

# 10c (F4). Attached HEAD create PR -> zero mutation to refs/heads/main, HEAD symref, or .git/index
new_case attached
orig_main="$(git_isolated -C "$REPO" rev-parse refs/heads/main)"
printf 'attached-create\n' > "$REPO/docs/edit.txt"
run_open_pr INPUT_BRANCH="auto/f4-create"
pushed_f4="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f4-create 2>/dev/null || true)"
pushed_parent="$(git_isolated --git-dir="$ORIGIN" rev-parse "${pushed_f4}^" 2>/dev/null || true)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] \
  && [ "$(git_isolated -C "$REPO" symbolic-ref HEAD)" = "refs/heads/main" ] \
  && [ -z "$(git_isolated -C "$REPO" diff --cached --name-only)" ] \
  && [ "$pushed_parent" = "$orig_main" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "created" ]; then
  ok "F4: attached main create leaves refs/heads/main, HEAD symref, and .git/index untouched"
else
  bad "F4 attached create" "rc=$RUN_RC main_same=$([ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] && echo yes || echo no) sym=$(git_isolated -C "$REPO" symbolic-ref HEAD 2>/dev/null || true) staged='$(git_isolated -C "$REPO" diff --cached --name-only)' parent_ok=$([ "$pushed_parent" = "$orig_main" ] && echo yes || echo no) stderr=$(cat "$T/stderr")"
fi

# 10d (F4). Attached HEAD with pre-existing unrelated staged change in .git/index preserves it untouched
new_case attached
orig_main="$(git_isolated -C "$REPO" rev-parse refs/heads/main)"
printf 'pre-staged-outside\n' > "$REPO/outside/tracked.txt"
git_isolated -C "$REPO" add outside/tracked.txt
printf 'scoped-docs-change\n' > "$REPO/docs/edit.txt"
run_open_pr INPUT_BRANCH="auto/f4-prestaged" INPUT_ADD_PATHS="docs"
pushed_f4="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f4-prestaged 2>/dev/null || true)"
staged_after="$(git_isolated -C "$REPO" diff --cached --name-only)"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] \
  && [ "$(git_isolated -C "$REPO" symbolic-ref HEAD)" = "refs/heads/main" ] \
  && [ "$staged_after" = "outside/tracked.txt" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${pushed_f4}:docs/edit.txt" 2>/dev/null || true)" = "scoped-docs-change" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${pushed_f4}:outside/tracked.txt" 2>/dev/null || true)" = "outside-v1" ]; then
  ok "F4: attached main preserves pre-existing unrelated staged entry in .git/index without leaking it into PR"
else
  bad "F4 attached pre-staged index" "rc=$RUN_RC staged='$staged_after' stderr=$(cat "$T/stderr")"
fi

# 10e (F4). Attached HEAD update PR -> zero mutation to refs/heads/main or .git/index
new_case attached
orig_main="$(git_isolated -C "$REPO" rev-parse refs/heads/main)"
seed_remote_branch "auto/f4-upd" "docs/edit.txt" $'v1-remote\n' >/dev/null
printf 'v2-attached-upd\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 81 "auto/f4-upd" "main" "F4 update" "Body" "")" > "$FIX/pulls.json"
run_open_pr INPUT_BRANCH="auto/f4-upd" INPUT_TITLE="F4 update" INPUT_BODY="Body"
pushed_f4="$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/f4-upd)"
pushed_parent="$(git_isolated --git-dir="$ORIGIN" rev-parse "${pushed_f4}^")"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] \
  && [ "$(git_isolated -C "$REPO" symbolic-ref HEAD)" = "refs/heads/main" ] \
  && [ -z "$(git_isolated -C "$REPO" diff --cached --name-only)" ] \
  && [ "$pushed_parent" = "$orig_main" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "updated" ]; then
  ok "F4: attached main update leaves refs/heads/main, HEAD symref, and .git/index untouched"
else
  bad "F4 attached update" "rc=$RUN_RC op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 10f (F4). Attached HEAD idempotent no-push PR -> zero mutation to refs/heads/main, .git/index, or remote
new_case attached
orig_main="$(git_isolated -C "$REPO" rev-parse refs/heads/main)"
old_oid="$(seed_remote_branch "auto/f4-idemp" "docs/edit.txt" $'v2-same\n')"
printf 'v2-same\n' > "$REPO/docs/edit.txt"
printf '[%s]\n' "$(pr_json 82 "auto/f4-idemp" "main" "F4 idemp" "Body" "")" > "$FIX/pulls.json"
run_open_pr INPUT_BRANCH="auto/f4-idemp" INPUT_TITLE="F4 idemp" INPUT_BODY="Body"
if [ "$RUN_RC" -eq 0 ] \
  && [ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] \
  && [ "$(git_isolated -C "$REPO" symbolic-ref HEAD)" = "refs/heads/main" ] \
  && [ -z "$(git_isolated -C "$REPO" diff --cached --name-only)" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" rev-parse refs/heads/auto/f4-idemp)" = "$old_oid" ] \
  && [ "$(read_out "$OUT_FILE" pull-request-operation)" = "none" ]; then
  ok "F4: attached main idempotent no-push leaves refs/heads/main, HEAD symref, .git/index, and remote untouched"
else
  bad "F4 attached idempotent" "rc=$RUN_RC op=$(read_out "$OUT_FILE" pull-request-operation) stderr=$(cat "$T/stderr")"
fi

# 10g (F4). Sequential two-invocation test on attached main (add-paths: docs then add-paths: outside)
new_case attached
orig_main="$(git_isolated -C "$REPO" rev-parse refs/heads/main)"
printf 'seq-docs-v2\n' > "$REPO/docs/edit.txt"
printf 'seq-outside-v2\n' > "$REPO/outside/tracked.txt"
run_open_pr INPUT_BRANCH="auto/f4-seq-docs" INPUT_ADD_PATHS="docs"
rc1="$RUN_RC"
op1="$(read_out "$OUT_FILE" pull-request-operation)"
: > "$OUT_FILE"
run_open_pr INPUT_BRANCH="auto/f4-seq-outside" INPUT_ADD_PATHS="outside"
rc2="$RUN_RC"
op2="$(read_out "$OUT_FILE" pull-request-operation)"
oid1="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f4-seq-docs 2>/dev/null || true)"
oid2="$(git_isolated --git-dir="$ORIGIN" rev-parse --verify refs/heads/auto/f4-seq-outside 2>/dev/null || true)"
if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] \
  && [ "$op1" = "created" ] && [ "$op2" = "created" ] \
  && [ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] \
  && [ "$(git_isolated -C "$REPO" symbolic-ref HEAD)" = "refs/heads/main" ] \
  && [ -z "$(git_isolated -C "$REPO" diff --cached --name-only)" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" rev-parse "${oid1}^")" = "$orig_main" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" rev-parse "${oid2}^")" = "$orig_main" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${oid1}:docs/edit.txt")" = "seq-docs-v2" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${oid1}:outside/tracked.txt")" = "outside-v1" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${oid2}:outside/tracked.txt")" = "seq-outside-v2" ] \
  && [ "$(git_isolated --git-dir="$ORIGIN" show "${oid2}:docs/edit.txt")" = "edit-v1" ]; then
  ok "F4: sequential two-invocation add-paths on attached main isolates both PRs without moving main"
else
  bad "F4 sequential attached invocations" "rc1=$rc1 rc2=$rc2 op1=$op1 op2=$op2 main_same=$([ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] && echo yes || echo no) stderr=$(cat "$T/stderr")"
fi

# 10h (R3-F5). Attached checkout branch != base fails closed before staging/committing/pushing
new_case attached
orig_main="$(git_isolated -C "$REPO" rev-parse refs/heads/main)"
printf 'wrong-base-change\n' > "$REPO/docs/edit.txt"
run_open_pr INPUT_BRANCH="auto/r3f5" INPUT_BASE="release"
if [ "$RUN_RC" -ne 0 ] \
  && grep -F -q "does not match base" "$T/stderr" \
  && [ "$(git_isolated -C "$REPO" rev-parse refs/heads/main)" = "$orig_main" ] \
  && [ -z "$(git_isolated -C "$REPO" diff --cached --name-only)" ] \
  && [ "$(gh_call_count "$GHLOG" "")" = "0" ] \
  && [ ! -s "$OUT_FILE" ]; then
  ok "R3-F5: attached checkout branch (main) != base (release) fails closed before any git/gh mutation"
else
  bad "R3-F5 attached branch != base" "rc=$RUN_RC gh=$(gh_call_count "$GHLOG" "") stderr=$(cat "$T/stderr")"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
