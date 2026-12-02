#!/usr/bin/env bash
#
# Tests for .github/workflows/version-check.yml, job version-check, step id: check.
#
# Verifies the narrow dependabot[bot] workflow-only exemption (LAB-8464):
# - Exempt ONLY when EVENT_NAME=pull_request, PR_AUTHOR=dependabot[bot], the diff
#   against origin/<base-ref> is non-empty, and every changed file matches
#   .github/workflows/*.yml or .github/workflows/*.yaml.
# - Never exempts code, plugin manifests, package.json, .github/dependabot.yml,
#   nested workflow subdirectories, non-YAML files, renames out of code into
#   .github/workflows/, empty diffs, non-dependabot authors, or non-PR events.
# - Normal version-check behavior (plugin.json bump + package.json parity) is
#   preserved unchanged for non-exempt PRs.
#
# The step's real `run:` block is EXTRACTED from the workflow YAML at run time,
# never mirrored, and run with `bash -e` (matching GitHub Actions default shell).
#
# Requires: bash (3.2+), git, jq, python3 with PyYAML.
#
# Usage: bash test/version-check.test.sh
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORKFLOW="${VERSION_CHECK_WORKFLOW:-$REPO_ROOT/.github/workflows/version-check.yml}"

WORKDIR="$(mktemp -d)" || { echo "ERROR: mktemp failed" >&2; exit 1; }
trap 'rm -rf -- "$WORKDIR"' EXIT

PASS=0
FAIL=0

ok()  { printf '  \033[32mPASS\033[0m  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() {
  printf '  \033[31mFAIL\033[0m  %s\n' "$1"
  printf '          expected: [%s]\n' "$2"
  printf '          actual:   [%s]\n' "$3"
  FAIL=$((FAIL + 1))
}

section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

for bin in python3 git jq; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: $bin is required" >&2; exit 1; }
done

# ── Static contract: extract the real step ───────────────────────────────────
section "Static contract — version-check.yml step id: check"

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
step = next((s for s in job.get("steps") or [] if s.get("id") == "check"), None)
check("job version-check has step id: check", step is not None, "step with id: check", "none")
if step is None:
    sys.exit(0)

body = step.get("run") or ""
check("step is a plain run: step (no uses:)", bool(body) and "uses" not in step, "run only", step.get("uses"))
check("run: body has no ${{ }} expressions (values arrive via env:)", "${{" not in body, "none", "contains ${{")
perms = job.get("permissions")
check("job asks for contents: read and nothing else", perms == {"contents": "read"}, "{'contents': 'read'}", perms)

env = step.get("env") or {}
want = {
    "EVENT_NAME": "${{ github.event_name }}",
    "PR_AUTHOR": "${{ github.event.pull_request.user.login }}",
    "PR_BASE_REF": "${{ github.event.pull_request.base.ref }}",
}
check("env: maps exactly EVENT_NAME, PR_AUTHOR, PR_BASE_REF", env == want, want, env)

(out / "check.sh").write_text(body)
PY

while IFS=$'\t' read -r verdict name exp act; do
  if [ "$verdict" = "PASS" ]; then ok "$name"; else bad "$name" "$exp" "$act"; fi
done < "$WORKDIR/static.tsv"

if [ ! -s "$WORKDIR/check.sh" ]; then
  printf '\n  passed: %d   failed: %d  (step missing — behavioural cases not run)\n' "$PASS" "$((FAIL + 1))"
  exit 1
fi

section "Syntax check"
if bash -n "$WORKDIR/check.sh" 2>"$WORKDIR/check.syn"; then
  ok "bash -n check.sh"
else
  bad "bash -n check.sh" "clean parse" "$(cat "$WORKDIR/check.syn")"
fi

# ── Test fixture helpers ─────────────────────────────────────────────────────
CASE_N=0

# new_repo <with_pkg_json> [base_branch]
# Creates a bare origin + clone with .claude-plugin/plugin.json at 1.0.0 and
# prints the clone path.
new_repo() {
  local with_pkg="$1"
  local base_branch="${2:-main}"
  CASE_N=$((CASE_N + 1))
  local root="$WORKDIR/case-${CASE_N}"
  local origin="$root/origin.git"
  local clone="$root/repo"
  mkdir -p "$root"
  git init -q --bare -b "$base_branch" "$origin"
  git clone -q "$origin" "$clone" 2>/dev/null
  git -C "$clone" config user.name "Test"
  git -C "$clone" config user.email "test@example.com"
  mkdir -p "$clone/.claude-plugin" "$clone/.github/workflows" "$clone/src"
  printf '{"name":"demo","version":"1.0.0"}\n' > "$clone/.claude-plugin/plugin.json"
  printf 'name: CI\n' > "$clone/.github/workflows/ci.yml"
  printf 'export const x = 1\n' > "$clone/src/app.ts"
  if [ "$with_pkg" = "yes" ]; then
    printf '{"name":"demo","version":"1.0.0"}\n' > "$clone/package.json"
  fi
  git -C "$clone" add -A
  git -C "$clone" commit -q -m "base"
  git -C "$clone" push -q -u origin "$base_branch"
  git -C "$clone" checkout -q -b pr-branch
  printf '%s' "$clone"
}

run_case() {
  local label="$1"
  local repo="$2"
  local expect_rc="$3"
  local expect_pat="$4"
  local event_name="$5"
  local pr_author="$6"
  local pr_base_ref="$7"

  local out_file="$WORKDIR/out-${CASE_N}.txt"
  local rc=0
  (
    cd "$repo" || exit 99
    env -i \
      PATH="$PATH" \
      HOME="$HOME" \
      TMPDIR="${TMPDIR:-/tmp}" \
      EVENT_NAME="$event_name" \
      PR_AUTHOR="$pr_author" \
      PR_BASE_REF="$pr_base_ref" \
      bash -e "$WORKDIR/check.sh"
  ) >"$out_file" 2>&1 || rc=$?

  local out
  out="$(cat "$out_file")"
  if [ "$rc" -ne "$expect_rc" ]; then
    bad "$label" "exit $expect_rc" "exit $rc ($out)"
    return
  fi
  if [ -n "$expect_pat" ] && ! printf '%s\n' "$out" | grep -qE -- "$expect_pat"; then
    bad "$label" "output matching /$expect_pat/" "$out"
    return
  fi
  ok "$label"
}

# ── Behavioural cases ────────────────────────────────────────────────────────
section "dependabot[bot] workflow-only exemption — positive cases"

# 1. Single .yml workflow update
r=$(new_repo no)
printf 'name: CI\n# bumped\n' > "$r/.github/workflows/ci.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "bump ci.yml"
run_case "dependabot[bot] PR modifying only .github/workflows/ci.yml passes" \
  "$r" 0 "Exempt: dependabot\[bot\] PR modifies only \.github/workflows/\*\.y\(a\)ml \(1 file\(s\)\)" \
  "pull_request" "dependabot[bot]" "main"

# 2. Multiple .yml and .yaml workflow updates
r=$(new_repo yes)
printf 'name: CI\n# bumped\n' > "$r/.github/workflows/ci.yml"
printf 'name: Release\n' > "$r/.github/workflows/release.yaml"
git -C "$r" add -A && git -C "$r" commit -q -m "bump workflows"
run_case "dependabot[bot] PR modifying multiple .yml and .yaml workflows passes" \
  "$r" 0 "Exempt:.*\(2 file\(s\)\)" \
  "pull_request" "dependabot[bot]" "main"

# 3. Non-main base ref
r=$(new_repo no "release/v1")
printf 'name: CI\n# bumped\n' > "$r/.github/workflows/ci.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "bump on release branch"
run_case "dependabot[bot] PR against non-main base branch passes when workflow-only" \
  "$r" 0 "Exempt:" \
  "pull_request" "dependabot[bot]" "release/v1"

section "dependabot[bot] exemption — negative / fail-closed cases"

# 4. Mixed diff: workflow + source code
r=$(new_repo no)
printf 'name: CI\n# bumped\n' > "$r/.github/workflows/ci.yml"
printf 'export const x = 2\n' > "$r/src/app.ts"
git -C "$r" add -A && git -C "$r" commit -q -m "mixed code"
run_case "dependabot[bot] mixed diff (workflow + src/app.ts) fails version check" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 5. Mixed diff: workflow + plugin manifest (unbumped)
r=$(new_repo no)
printf 'name: CI\n# bumped\n' > "$r/.github/workflows/ci.yml"
printf '{"name":"demo-edited","version":"1.0.0"}\n' > "$r/.claude-plugin/plugin.json"
git -C "$r" add -A && git -C "$r" commit -q -m "mixed manifest"
run_case "dependabot[bot] mixed diff (workflow + plugin.json) fails version check" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 6. Mixed diff: workflow + package.json
r=$(new_repo yes)
printf 'name: CI\n# bumped\n' > "$r/.github/workflows/ci.yml"
printf '{"name":"demo","version":"1.0.0","dependencies":{"a":"1.0.0"}}\n' > "$r/package.json"
git -C "$r" add -A && git -C "$r" commit -q -m "mixed package.json"
run_case "dependabot[bot] mixed diff (workflow + package.json) fails version check" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 7. .github/dependabot.yml (outside .github/workflows/)
r=$(new_repo no)
printf 'version: 2\n' > "$r/.github/dependabot.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "edit dependabot.yml"
run_case "dependabot[bot] editing .github/dependabot.yml is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 8. Nested subdirectory under .github/workflows/
r=$(new_repo no)
mkdir -p "$r/.github/workflows/sub"
printf 'name: Nested\n' > "$r/.github/workflows/sub/nested.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "nested workflow file"
run_case "dependabot[bot] editing .github/workflows/sub/nested.yml is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 9. Non-YAML file inside .github/workflows/
r=$(new_repo no)
printf 'notes\n' > "$r/.github/workflows/README.md"
git -C "$r" add -A && git -C "$r" commit -q -m "non-yaml in workflows"
run_case "dependabot[bot] editing .github/workflows/README.md is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 10. Rename from src/app.ts into .github/workflows/sneaky.yml (--no-renames catches deletion)
r=$(new_repo no)
git -C "$r" mv src/app.ts .github/workflows/sneaky.yml
git -C "$r" commit -q -m "rename code into workflows"
run_case "dependabot[bot] renaming src/app.ts -> .github/workflows/sneaky.yml is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 11. Empty diff (0 changed files)
r=$(new_repo no)
git -C "$r" commit -q --allow-empty -m "empty commit"
run_case "dependabot[bot] empty diff fails closed (NOT exempt)" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]" "main"

# 12. Human author editing only .github/workflows/ci.yml
r=$(new_repo no)
printf 'name: CI\n# human edit\n' > "$r/.github/workflows/ci.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "human workflow edit"
run_case "human author modifying only .github/workflows/ci.yml is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "octocat" "main"

# 13. Lookalike bot author name
r=$(new_repo no)
printf 'name: CI\n# spoof\n' > "$r/.github/workflows/ci.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "lookalike author"
run_case "lookalike author dependabot[bot]2 is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "pull_request" "dependabot[bot]2" "main"

# 14. Non-pull_request event (e.g., push)
r=$(new_repo no)
printf 'name: CI\n# push\n' > "$r/.github/workflows/ci.yml"
git -C "$r" add -A && git -C "$r" commit -q -m "workflow edit"
run_case "non-pull_request event (push) by dependabot[bot] is NOT exempt" \
  "$r" 1 "plugin\.json version not bumped" \
  "push" "dependabot[bot]" "main"

section "Normal version-check behaviour preserved"

# 15. Human PR bumping plugin.json (no package.json)
r=$(new_repo no)
printf '{"name":"demo","version":"1.0.1"}\n' > "$r/.claude-plugin/plugin.json"
git -C "$r" add -A && git -C "$r" commit -q -m "bump 1.0.1"
run_case "normal PR bumping plugin.json passes" \
  "$r" 0 "Version bumped: 1\.0\.0 -> 1\.0\.1" \
  "pull_request" "octocat" "main"

# 16. Human PR bumping plugin.json + matching package.json
r=$(new_repo yes)
printf '{"name":"demo","version":"1.0.1"}\n' > "$r/.claude-plugin/plugin.json"
printf '{"name":"demo","version":"1.0.1"}\n' > "$r/package.json"
git -C "$r" add -A && git -C "$r" commit -q -m "bump both 1.0.1"
run_case "normal PR bumping plugin.json + matching package.json passes" \
  "$r" 0 "package\.json version matches plugin\.json: 1\.0\.1" \
  "pull_request" "octocat" "main"

# 17. Human PR bumping plugin.json with mismatched package.json
r=$(new_repo yes)
printf '{"name":"demo","version":"1.0.1"}\n' > "$r/.claude-plugin/plugin.json"
git -C "$r" add -A && git -C "$r" commit -q -m "bump plugin only"
run_case "normal PR with package.json mismatch still fails" \
  "$r" 1 "package\.json version \(1\.0\.0\) does not match plugin\.json version \(1\.0\.1\)" \
  "pull_request" "octocat" "main"

printf '\n  passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
