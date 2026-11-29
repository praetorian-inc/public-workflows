#!/usr/bin/env bash
#
# Tests for .github/workflows/version-check.yml, job version-check, step
# "Check version was bumped".
#
# The step skips the plugin.json bump only when BOTH are true:
#   - AUTHOR is exactly praetorian-ci-repin[bot]
#   - every changed path (git diff --name-only origin/main...HEAD) is under
#     .github/workflows/, or is exactly .github/dependabot.yml or
#     .github/repin-public-workflows.yml
# An empty diff, a missing or empty author, any other author, and any other
# path keep the bump check. Versions in the fixture match, so a kept check
# exits non-zero with "plugin.json version not bumped". A skip exits 0 with
# the repin-only line and does not reach that comparison.
#
# The step's real `run:` block is EXTRACTED from the workflow YAML at run time,
# never mirrored, and run the way GitHub runs a step with no shell: key
# (`bash -e`, no pipefail) with exactly the variable its env: block declares.
# An untracked file named praetorian-ci-repinb sits in the worktree so an
# unquoted [bot] glob would expand; the login must still match literally.
#
# Requires: bash (3.2+), python3 with PyYAML, git, jq.
#
# Usage: bash test/version-check-pin-only.test.sh
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# VERSION_CHECK_WORKFLOW points the suite at another copy (used to mutation-test it).
WORKFLOW="${VERSION_CHECK_WORKFLOW:-$REPO_ROOT/.github/workflows/version-check.yml}"

WORKDIR="$(mktemp -d)" || { echo "ERROR: mktemp failed" >&2; exit 1; }
trap 'rm -rf -- "$WORKDIR"' EXIT

PASS=0
FAIL=0
REPO=""
OUT=""
RC=0
SCRIPT="$WORKDIR/check.sh"

ok()  { printf '  \033[32mPASS\033[0m  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() {
  printf '  \033[31mFAIL\033[0m  %s\n' "$1"
  printf '          expected: [%s]\n' "$2"
  printf '          actual:   [%s]\n' "$3"
  FAIL=$((FAIL + 1))
}

section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

for dep in python3 git jq; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERROR: $dep is required" >&2; exit 1; }
done

# ── Static contract: extract the real step ───────────────────────────────────
section "Static contract — the step the cases run"

python3 - "$WORKFLOW" "$WORKDIR" > "$WORKDIR/static.tsv" <<'PY' || { echo "ERROR: static extraction failed" >&2; exit 1; }
import pathlib
import sys

import yaml

wf = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
out = pathlib.Path(sys.argv[2])


def check(name, cond, expected="", actual=""):
    if cond:
        print("PASS\t%s" % name)
    else:
        print("FAIL\t%s\t%s\t%s" % (name, expected, str(actual).replace("\n", " ")))


job = (wf.get("jobs") or {}).get("version-check") or {}
step = next(
    (s for s in job.get("steps") or [] if s.get("name") == "Check version was bumped"),
    None,
)
check("job version-check has step Check version was bumped", step is not None, "that step", "none")
if step is None:
    sys.exit(0)

body = step.get("run") or ""
check("step is a plain run: step (no uses:)", bool(body) and "uses" not in step, "run only", step.get("uses"))
check("run: body has no ${{ }} expressions (AUTHOR arrives via env:)", "${{" not in body, "none", "contains ${{")
shells = [s for s in (
    step.get("shell"),
    ((job.get("defaults") or {}).get("run") or {}).get("shell"),
    ((wf.get("defaults") or {}).get("run") or {}).get("shell"),
) if s]
check("step runs in the default shell (bash -e, no pipefail)", not shells, "no shell: override", shells)
env = step.get("env") or {}
want = {"AUTHOR": "${{ github.event.pull_request.user.login }}"}
check("env: passes the pull request author and nothing else", env == want, want, env)

(out / "check.sh").write_text(body)
PY

while IFS=$'\t' read -r verdict name exp act; do
  [ -n "${verdict:-}" ] || continue
  if [ "$verdict" = "PASS" ]; then ok "$name"; else bad "$name" "$exp" "$act"; fi
done < "$WORKDIR/static.tsv"

if [ ! -s "$SCRIPT" ]; then
  printf '\n  passed: %d   failed: %d  (step missing — behavioural cases not run)\n' "$PASS" "$((FAIL + 1))"
  exit 1
fi

section "Syntax checks"
if bash -n "$SCRIPT" 2>"$WORKDIR/check.syn"; then
  ok "bash -n check.sh"
else
  bad "bash -n check.sh" "clean parse" "$(cat "$WORKDIR/check.syn")"
fi

# new_repo leaves REPO at a commit whose plugin.json version matches HEAD,
# with origin/main pointing at that commit. An untracked praetorian-ci-repinb
# is the glob bait for an unquoted [bot].
new_repo() {
  REPO="$(mktemp -d "$WORKDIR/repo.XXXXXX")" || return 1
  git -C "$REPO" init -q -b main --template= || return 1
  git -C "$REPO" config user.email "tester@example.com" || return 1
  git -C "$REPO" config user.name "tester" || return 1
  git -C "$REPO" config commit.gpgsign false || return 1
  git -C "$REPO" config core.quotepath false || return 1
  mkdir -p -- "$REPO/.claude-plugin" || return 1
  printf '%s\n' '{"version":"1.0.0"}' > "$REPO/.claude-plugin/plugin.json"
  git -C "$REPO" add -- .claude-plugin/plugin.json || return 1
  git -C "$REPO" commit -q --no-verify -m base || return 1
  git -C "$REPO" update-ref refs/remotes/origin/main HEAD || return 1
  : > "$REPO/praetorian-ci-repinb"
}

apply_ops() {
  local ops="$1" rest part path
  [ "$ops" = "none" ] && return 0
  if [ "$ops" = "delete-retired" ]; then
    mkdir -p -- "$REPO/.github/workflows"
    printf '%s\n' 'retired' > "$REPO/.github/workflows/retired.yml"
    git -C "$REPO" add -- .github/workflows/retired.yml || return 1
    git -C "$REPO" commit -q --no-verify -m 'add retired' || return 1
    git -C "$REPO" update-ref refs/remotes/origin/main HEAD || return 1
    git -C "$REPO" rm -q -- .github/workflows/retired.yml || return 1
    git -C "$REPO" commit -q --no-verify -m 'drop retired' || return 1
    return 0
  fi
  rest="$ops"
  while [ -n "$rest" ]; do
    part="${rest%%;*}"
    case "$rest" in
      *';'*) rest="${rest#*;}" ;;
      *) rest="" ;;
    esac
    case "$part" in
      add:*)
        path="${part#add:}"
        mkdir -p -- "$(dirname -- "$REPO/$path")"
        printf '%s\n' 'changed' > "$REPO/$path"
        git -C "$REPO" add -- "$path" || return 1
        ;;
      touch-plugin)
        printf '%s\n' '{"version":"1.0.0","name":"changed"}' > "$REPO/.claude-plugin/plugin.json"
        git -C "$REPO" add -- .claude-plugin/plugin.json || return 1
        ;;
      *)
        printf 'unknown op: %s\n' "$part" >&2
        return 1
        ;;
    esac
  done
  git -C "$REPO" commit -q --no-verify -m change || return 1
}

# run_step <author-spec>
# author-spec: bot | unset | empty | trailingspace | any other literal login.
run_step() {
  local author_spec="$1" author_value
  if [ "$author_spec" = "unset" ]; then
    OUT="$(
      cd "$REPO" && env -i \
        PATH="$PATH" \
        HOME="${HOME:-/tmp}" \
        TMPDIR="${TMPDIR:-/tmp}" \
        LC_ALL=C \
        GIT_CONFIG_NOSYSTEM=1 \
        GIT_CONFIG_GLOBAL=/dev/null \
        bash -e "$SCRIPT" 2>&1
    )"
  else
    case "$author_spec" in
      bot) author_value='praetorian-ci-repin[bot]' ;;
      empty) author_value='' ;;
      trailingspace) author_value='praetorian-ci-repin[bot] ' ;;
      *) author_value="$author_spec" ;;
    esac
    OUT="$(
      cd "$REPO" && env -i \
        PATH="$PATH" \
        HOME="${HOME:-/tmp}" \
        TMPDIR="${TMPDIR:-/tmp}" \
        LC_ALL=C \
        GIT_CONFIG_NOSYSTEM=1 \
        GIT_CONFIG_GLOBAL=/dev/null \
        AUTHOR="$author_value" \
        bash -e "$SCRIPT" 2>&1
    )"
  fi
  RC=$?
}

expect_skip() {
  local name="$1" want="Repin-only diff; plugin.json version bump not required."
  if [ "$RC" -eq 0 ] && [ "$OUT" = "$want" ]; then
    ok "$name"
  else
    bad "$name" "rc=0, $want" "rc=$RC, $OUT"
  fi
}

expect_keep() {
  local name="$1"
  if [ "$RC" -ne 0 ] \
    && printf '%s\n' "$OUT" | grep -q 'plugin.json version not bumped' \
    && ! printf '%s\n' "$OUT" | grep -q 'Repin-only diff'; then
    ok "$name"
  else
    bad "$name" "rc!=0, version not bumped, no repin-only line" "rc=$RC, $OUT"
  fi
}

run_case() {
  local name="$1" expect="$2" author="$3" ops="$4"
  if ! new_repo; then
    bad "$name" "fixture repo" "git init failed"
    return
  fi
  if ! apply_ops "$ops"; then
    bad "$name" "fixture commit" "op failed: $ops"
    return
  fi
  run_step "$author"
  case "$expect" in
    skip) expect_skip "$name" ;;
    keep) expect_keep "$name" ;;
    *) bad "$name" "skip or keep" "$expect" ;;
  esac
}

# expect, author, ops, name — tab-separated. Ops are semicolon-separated.
section "Pin-only diffs from the repin bot skip the bump"
while IFS=$'\t' read -r expect author ops name; do
  case "${expect:-}" in
    ''|\#*) continue ;;
  esac
  run_case "$name" "$expect" "$author" "$ops"
done <<'CASES'
skip	bot	add:.github/workflows/version-check.yml	bot and one workflow file
skip	bot	add:.github/workflows/calls/pin.yml	bot and a nested workflow path
skip	bot	add:.github/workflows/my pin.yml	bot and a workflow path with a space
skip	bot	add:.github/workflows/foo[bot].yml	bot and a workflow path with glob characters
skip	bot	add:.github/workflows/notes.txt	bot and a non-yaml file under workflows
skip	bot	add:.github/dependabot.yml	bot and exactly .github/dependabot.yml
skip	bot	add:.github/repin-public-workflows.yml	bot and exactly the repin opt-out file
skip	bot	add:.github/workflows/a.yml;add:.github/dependabot.yml;add:.github/repin-public-workflows.yml	bot and every allowed kind together
skip	bot	delete-retired	bot and a deleted workflow file
keep	bot	none	empty diff, even from the bot
keep	unset	add:.github/workflows/pin.yml	workflow-only diff with AUTHOR unset
keep	empty	add:.github/workflows/pin.yml	workflow-only diff with AUTHOR empty
keep	octocat	add:.github/workflows/pin.yml	workflow-only diff from another author
keep	dependabot[bot]	add:.github/workflows/pin.yml	workflow-only diff from dependabot[bot]
keep	praetorian-ci-repin	add:.github/workflows/pin.yml	login missing the [bot] suffix
keep	trailingspace	add:.github/workflows/pin.yml	login with a trailing space
keep	PRAETORIAN-CI-REPIN[bot]	add:.github/workflows/pin.yml	login compared case-sensitively
keep	praetorian-ci-repin[bot]extra	add:.github/workflows/pin.yml	login with an extra suffix
keep	praetorian-ci-repinb	add:.github/workflows/pin.yml	glob expansion of [bot] is not the login
keep	bot	add:README.md	bot and a path outside the allowlist
keep	bot	add:.github/other.yml	bot and another file under .github
keep	bot	add:.github/workflows-evil/pin.yml	bot and a prefix that only looks like workflows/
keep	bot	add:.github/workflows	bot and a file named .github/workflows
keep	bot	add:nested/.github/dependabot.yml	bot and dependabot.yml not at the exact path
keep	bot	add:.github/dependabot.yaml	bot and dependabot.yaml is not the exact name
keep	bot	add:.github/repin-public-workflows.yml.bak	bot and a suffix of the opt-out name
keep	bot	add:.github/workflows/pin.yml;add:README.md	bot and one disallowed path among allowed ones
keep	bot	touch-plugin	bot and a plugin.json edit is not pin-only
CASES

printf '\n  passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
