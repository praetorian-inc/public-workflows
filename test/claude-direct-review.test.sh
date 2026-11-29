#!/usr/bin/env bash
#
# Tests for two-job direct review posting and hardening in
# .github/workflows/claude-code.yml.
#
# Covers:
#   1. Static workflow contract (.github/workflows/claude-code.yml via python3
#      + PyYAML + test/workflow_contract.py): least-privilege two-job split,
#      output referential integrity, tokenized claude_args, trusted helper
#      checkout, Actions if: truth tables, and extracted step syntax checks.
#   2. Behavioral tests on .github/actions/stage-review-skills/extract-claude-review.sh.
#   3. Behavioral tests on .github/actions/stage-review-skills/log-claude-denials.sh.
#   4. Behavioral tests on the real extracted "Post PR review" JS block.
#   5. Behavioral tests on extracted "Build review context" / "Fetch and
#      sanitize PR metadata", direct fetch-pr-metadata.sh sanitizer tests,
#      "Check Test Requirements", and "Extract and validate Claude review".
#
# Requires: bash (3.2+), python3 with PyYAML, node, git, openssl.
# Usage: bash test/claude-direct-review.test.sh
#
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORKFLOW="${CLAUDE_WORKFLOW:-$REPO_ROOT/.github/workflows/claude-code.yml}"
EXTRACT_SCRIPT="$REPO_ROOT/.github/actions/stage-review-skills/extract-claude-review.sh"
CLASSIFY_SCRIPT="$REPO_ROOT/.github/actions/stage-review-skills/classify-claude-failure.sh"
DENIALS_SCRIPT="$REPO_ROOT/.github/actions/stage-review-skills/log-claude-denials.sh"
FETCH_META_SCRIPT="$REPO_ROOT/.github/actions/stage-review-skills/fetch-pr-metadata.sh"

WORKDIR="$(mktemp -d)" || { echo "ERROR: mktemp failed" >&2; exit 1; }
cleanup() { chmod -R u+rwX -- "$WORKDIR" 2>/dev/null || true; rm -rf -- "$WORKDIR"; }
trap cleanup EXIT

EXTRACT="$WORKDIR/extracted"
mkdir -p "$EXTRACT" "$WORKDIR/bin"

PASS=0; FAIL=0
ok()        { printf '  \033[32mPASS\033[0m  %s\n' "$1"; PASS=$((PASS + 1)); }
bad()       { printf '  \033[31mFAIL\033[0m  %s\n          expected: [%s]\n          actual:   [%s]\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
section()   { printf '\n\033[1m%s\033[0m\n' "$1"; }

for dep in python3 node git openssl; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERROR: $dep is required" >&2; exit 1; }
done

# ── 1. Static workflow contract ──────────────────────────────────────────────
section "1. Static workflow contract — two-job split, claude_args, and if: gates"

python3 -B - "$WORKFLOW" "$EXTRACT" "$REPO_ROOT/test" > "$WORKDIR/static.tsv" <<'PY' || { echo "ERROR: static extraction failed" >&2; exit 1; }
import pathlib, re, sys, yaml

sys.path.insert(0, sys.argv[3])
from workflow_contract import (
    ExprError, claude_code_action_steps, claude_tokens, evaluate, flag_values, tool_list,
)

wf = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
out = pathlib.Path(sys.argv[2])
jobs = wf.get("jobs") or {}


def check(name, cond, expected="", actual=""):
    print(f"PASS\t{name}" if cond else f"FAIL\t{name}\t{expected}\t{str(actual).replace(chr(10), ' ')}")


def find_step(steps, *, name=None, step_id=None):
    return next((s for s in steps if (name and s.get("name") == name) or (step_id and s.get("id") == step_id)), None)


def _ctx(*, cancelled=False, ok=True, needs=None, steps=None, inputs=None):
    return {
        "always()": True,
        "cancelled()": cancelled,
        "success()": (not cancelled) and ok,
        "failure()": (not cancelled) and (not ok),
        "needs": needs or {},
        "steps": steps or {},
        "inputs": inputs or {},
    }


def check_if(label, cond_str, ctx, want):
    try:
        got = evaluate(cond_str, ctx)
    except ExprError as exc:
        check(label, False, "evaluable condition", f"{cond_str} ({exc})")
        return
    check(label, got == want, "run" if want else "skip", f"{'run' if got else 'skip'} for if: {cond_str}")


# Two-job least-privilege separation
review_job, post_job = jobs.get("claude-code-action"), jobs.get("post-feedback")
check("claude-code-action and post-feedback jobs exist", isinstance(review_job, dict) and isinstance(post_job, dict))
if not isinstance(review_job, dict) or not isinstance(post_job, dict):
    sys.exit(0)

review_steps, post_steps = review_job.get("steps") or [], post_job.get("steps") or []
check("claude-code-action permissions are read-only", review_job.get("permissions") == {"contents": "read", "pull-requests": "read"}, {"contents": "read", "pull-requests": "read"}, review_job.get("permissions"))
check("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is absent from claude-code-action.env", "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB" not in (review_job.get("env") or {}), "absent", (review_job.get("env") or {}).get("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"))
check("post-feedback needs claude-code-action", post_job.get("needs") in ("claude-code-action", ["claude-code-action"]), "claude-code-action", post_job.get("needs"))
check("post-feedback permissions are pull-requests:write only", post_job.get("permissions") == {"pull-requests": "write"}, {"pull-requests": "write"}, post_job.get("permissions"))
check("post-feedback has zero checkout steps", not [s for s in post_steps if str(s.get("uses", "")).startswith("actions/checkout@")])
post_yaml = yaml.safe_dump(post_job)
check("post-feedback has zero references to ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY" not in post_yaml)

for jname, jsteps in (("claude-code-action", review_steps), ("post-feedback", post_steps)):
    hrs = [s for s in jsteps if str(s.get("uses", "")).startswith("step-security/harden-runner@")]
    check(f"{jname} has Harden-Runner with disable-sudo-and-containers=true", len(hrs) == 1 and (hrs[0].get("with") or {}).get("disable-sudo-and-containers") is True)

# Output wiring referential integrity
declared_outputs = set((review_job.get("outputs") or {}).keys())
referenced_outputs = set(re.findall(r"needs\.claude-code-action\.outputs\.([A-Za-z0-9_-]+)", post_yaml))
required_outputs = {"review_output", "review_head_sha", "test_requirements_failed"}
check("every post-feedback reference to claude-code-action.outputs is declared", bool(referenced_outputs) and referenced_outputs <= declared_outputs, sorted(referenced_outputs), sorted(referenced_outputs - declared_outputs))
check("claude-code-action declares review_output, review_head_sha, test_requirements_failed", required_outputs <= declared_outputs, sorted(required_outputs), sorted(required_outputs - declared_outputs))

# Self-check workflow_contract.flag_values (--flag=value and bare -- stop)
fv_self = flag_values(claude_tokens('--allowedTools="Read,Grep" -- --disallowedTools Write'))
check(
    "workflow_contract.flag_values handles --flag=value and stops at bare --",
    tool_list(fv_self.get("allowedTools", [])) == ["Read", "Grep"] and "disallowedTools" not in fv_self,
    {"allowedTools": ["Read,Grep"]},
    fv_self,
)

# Self-check workflow_contract.evaluate (precedence, GHA equality, implicit success(), fail-closed ExprError)
for expr, ctx_v, want in (
    ("true || false && false", _ctx(), True),
    ("!'a' == true", _ctx(), False),
    ("!('a' == true)", _ctx(), True),
    ("'True' == 'true'", _ctx(), True),
    ("'true' == true", _ctx(), False),
    ("null == ''", _ctx(), True),
    ("false == '  '", _ctx(), True),
    ("null == false", _ctx(), True),
    ("'it''s' == 'it''s'", _ctx(), True),
    ("true", _ctx(ok=False), False),
    ("always() && true", _ctx(ok=False), True),
):
    check_if(f"workflow_contract.evaluate: {expr} (ok={ctx_v['success()']})", expr, ctx_v, want)
for lbl, expr, ctx_v in (
    ("unsupported function", "contains('a','a')", _ctx()),
    ("unsupported context", "env.FOO", _ctx()),
    ("missing status key", "true", {}),
    ("trailing tokens", "true false", _ctx()),
):
    raised = False
    try:
        evaluate(expr, ctx_v)
    except ExprError:
        raised = True
    check(f"workflow_contract.evaluate rejects {lbl} ({expr}) with ExprError", raised, "ExprError", "no error")

# Build review context omits metadata/gh env & calls; Fetch and sanitize PR metadata sits inside _pw window
ctx_step = find_step(review_steps, name="Build review context (PR diff + changed files)")
ctx_env = (ctx_step or {}).get("env") or {}
ctx_run = (ctx_step or {}).get("run") or ""
forbid_ctx_env = {"PR_BODY", "PR_TITLE", "PR_AUTHOR", "GH_TOKEN", "REPO", "PR_NUMBER"}
check(
    "Build review context omits PR metadata/gh env vars and does not call gh pr view",
    isinstance(ctx_step, dict)
    and not (forbid_ctx_env & set(ctx_env.keys()))
    and "github.event.pull_request.body" not in yaml.safe_dump(ctx_env)
    and "gh pr view" not in ctx_run,
    "omitted + no gh pr view",
    f"env={sorted(ctx_env.keys())} gh_pr_view={'gh pr view' in ctx_run}",
)

idx_pw = next((i for i, s in enumerate(review_steps) if s.get("name") == "Checkout stage script (same SHA as this reusable)"), -1)
idx_fm = next((i for i, s in enumerate(review_steps) if s.get("name") == "Fetch and sanitize PR metadata"), -1)
idx_rm = next((i for i, s in enumerate(review_steps) if s.get("name") == "Remove stage-script checkout"), -1)
check("Fetch and sanitize PR metadata runs strictly inside _pw checkout window", 0 <= idx_pw < idx_fm < idx_rm, "idx_pw < idx_fm < idx_rm", (idx_pw, idx_fm, idx_rm))
fm_step = review_steps[idx_fm] if idx_fm >= 0 else {}
fm_env, fm_run = fm_step.get("env") or {}, fm_step.get("run") or ""
fm_if = str(fm_step.get("if", ""))
for lbl, ok_v, emp, want in (
    ("non-empty scope", True, "", True),
    ("empty_scope=true", True, "true", False),
    ("prior step failed", False, "", False),
):
    check_if(f"Fetch and sanitize PR metadata if: {lbl}", fm_if, _ctx(ok=ok_v, steps={"context": {"outputs": {"empty_scope": emp}}}), want)
check(
    "Fetch and sanitize PR metadata wires CHECKOUT_OK, runs _pw fetch-pr-metadata.sh, and has empty fallback",
    fm_env.get("CHECKOUT_OK") == "${{ steps.checkout-pw.outcome }}"
    and "_pw/.github/actions/stage-review-skills/fetch-pr-metadata.sh" in fm_run
    and '{"title":"","body":"","author":{"login":""},"changedFiles":null,"additions":null,"deletions":null}' in fm_run,
)

# Tokenized claude_args & inputs on every anthropics/claude-code-action step
action_entries = claude_code_action_steps(wf)
check("claude-code-action has claude-review and claude-review-retry steps", [sid for sid, _, _ in action_entries] == ["claude-review", "claude-review-retry"])
REQ_ALLOW = {
    "Read", "Grep", "Glob",
    "mcp__graphify__query_graph", "mcp__graphify__get_node", "mcp__graphify__get_neighbors",
    "mcp__graphify__get_community", "mcp__graphify__god_nodes", "mcp__graphify__graph_stats",
    "mcp__graphify__shortest_path",
}
REQ_DENY = {
    "Bash",
    "Read(//proc/**)", "Read(//**/.env)", "Read(//**/.env.*)",
    "Read(.git/**)", "Read(~/.ssh/**)", "Read(~/.aws/**)",
    "Bash(gh pr comment:*)", "Bash(gh pr view:*)",
    "mcp__graphify__list_prs", "mcp__graphify__get_pr_impact", "mcp__graphify__triage_prs",
}
FORBID_DENY = {"Read(/proc/**)", "Read(**/.env)", "Read(**/.env.*)"}

for sid, st, expanded in action_entries:
    sw = st.get("with") or {}
    check(f"{sid}: track_progress='false' and classify_inline_comments='false'", sw.get("track_progress") == "false" and sw.get("classify_inline_comments") == "false", ("false", "false"), (sw.get("track_progress"), sw.get("classify_inline_comments")))
    toks = claude_tokens(expanded)
    flags = flag_values(toks)
    sys_prompts = flags.get("append-system-prompt", [])
    check(f"{sid}: --append-system-prompt passed exactly once", toks.count("--append-system-prompt") == 1 and len(sys_prompts) == 1)
    deliv = sys_prompts[0].split("DELIVERY:", 1)[1].split("SCOPE:", 1)[0] if len(sys_prompts) == 1 and "DELIVERY:" in sys_prompts[0] else ""
    check(
        f"{sid}: --append-system-prompt DELIVERY names .claude-review/pr-metadata.json and forbids gh pr view/diff",
        bool(deliv) and ".claude-review/pr-metadata.json" in deliv and "gh pr view" in deliv and "gh pr diff" in deliv,
    )
    allowed = set(tool_list(flags.get("allowedTools", []) + flags.get("allowed-tools", [])))
    disallowed = set(tool_list(flags.get("disallowedTools", []) + flags.get("disallowed-tools", [])))
    bash_allow = sorted(t for t in allowed if t == "Bash" or t.startswith("Bash("))
    check(f"{sid}: --allowedTools has zero Bash entries", not bash_allow, "none", bash_allow)
    check(f"{sid}: --allowedTools keeps Read/Grep/Glob and 7 read-only graphify MCP tools", REQ_ALLOW <= allowed, "all present", sorted(REQ_ALLOW - allowed))
    check(f"{sid}: --disallowedTools includes Bash, anchored Read, gh pr, and mutating graphify denies", REQ_DENY <= disallowed, "all present", sorted(REQ_DENY - disallowed))
    check(f"{sid}: --disallowedTools omits unanchored Read(/proc/**) and Read(**/.env*)", not (disallowed & FORBID_DENY), "none", sorted(disallowed & FORBID_DENY))
    check(f"{sid}: zero overlap between allowedTools and disallowedTools", not (allowed & disallowed), "none", sorted(allowed & disallowed))

# Trusted-SHA helper checkout, helper if: gate, helper copy, and stale execution-file resets
clear_h = find_step(review_steps, name="Clear _trace before post-review helpers checkout")
ch = find_step(review_steps, name="Checkout post-review helpers")
cp_h = find_step(review_steps, name="Copy post-review helpers out of workspace")
chw = (ch or {}).get("with") or {}
check(
    "Checkout post-review helpers pins workflow_repository, workflow_sha, persist-credentials=false",
    isinstance(ch, dict) and str(ch.get("uses", "")).startswith("actions/checkout@")
    and chw.get("repository") == "${{ job.workflow_repository }}"
    and chw.get("ref") == "${{ job.workflow_sha }}"
    and chw.get("persist-credentials") is False,
)
check("Checkout post-review helpers sets continue-on-error=true", isinstance(ch, dict) and ch.get("continue-on-error") is True, True, (ch or {}).get("continue-on-error"))
helper_ifs = [str((s or {}).get("if", "")).strip() for s in (clear_h, ch, cp_h)]
check(
    "post-review helper steps exist and share an identical non-empty if: condition",
    all(isinstance(s, dict) for s in (clear_h, ch, cp_h)) and bool(helper_ifs[0]) and len(set(helper_ifs)) == 1,
    "3 steps with identical non-empty if:",
    helper_ifs,
)
if helper_ifs[0]:
    for lbl, canc, ok_v, emp, pri, ret, want in (
        ("primary success", False, True, "", "success", "skipped", True),
        ("unrecovered primary failure (always())", False, False, "", "failure", "skipped", True),
        ("retry failure", False, False, "", "failure", "failure", True),
        ("retry success", False, True, "", "failure", "success", True),
        ("pre-review failure (both review steps skipped)", False, False, "", "skipped", "skipped", False),
        ("empty_scope=true", False, True, "true", "skipped", "skipped", False),
        ("cancelled run (!cancelled())", True, False, "", "failure", "skipped", False),
    ):
        st_map = {"context": {"outputs": {"empty_scope": emp}}, "claude-review": {"outcome": pri}, "claude-review-retry": {"outcome": ret}}
        check_if(f"post-review helpers if: {lbl}", helper_ifs[0], _ctx(cancelled=canc, ok=ok_v, steps=st_map), want)
cp_run = (cp_h or {}).get("run") or ""
need_helpers = ("check-graphify-use.sh", "classify-claude-failure.sh", "extract-claude-review.sh", "log-claude-denials.sh")
check("Copy post-review helpers copies all four helpers from _trace/ to $RUNNER_TEMP", all(h in cp_run for h in need_helpers) and "_trace/" in cp_run and "$RUNNER_TEMP" in cp_run)
rst1 = (find_step(review_steps, name="Configure graphify MCP server and reset query log") or {}).get("run") or ""
rst2_st = find_step(review_steps, name="Reset graphify query log for the retry") or {}
rst2_env, rst2_run = rst2_st.get("env") or {}, rst2_st.get("run") or ""
check("Configure graphify MCP server and reset query log clears $RUNNER_TEMP/claude-execution-output.json", "rm -f" in rst1 and "$RUNNER_TEMP/claude-execution-output.json" in rst1)
check("Retry reset clears claude-execution-output.json and PRIMARY_EXEC_FILE", "rm -f" in rst2_run and "$RUNNER_TEMP/claude-execution-output.json" in rst2_run and "$PRIMARY_EXEC_FILE" in rst2_run and rst2_env.get("PRIMARY_EXEC_FILE") == "${{ steps.claude-review.outputs.execution_file }}")

# Security-critical if: truth tables
def _need(res, *, started="true", empty="", trf=""):
    return {"claude-code-action": {"result": res, "outputs": {"started": started, "empty_scope": empty, "test_requirements_failed": trf}}}


post_if = str(post_job.get("if", ""))
for lbl, res, started, trf, canc, want in (
    ("success", "success", "true", "", False, True),
    ("failure with test_requirements_failed=true", "failure", "true", "true", False, True),
    ("failure without test_requirements_failed", "failure", "true", "", False, False),
    ("timeout (cancelled + started=true)", "cancelled", "true", "", False, True),
    ("concurrency-replaced (started empty)", "cancelled", "", "", False, False),
    ("run cancelled after success", "success", "true", "", True, False),
    ("run cancelled on timeout", "cancelled", "true", "", True, False),
    ("skipped", "skipped", "", "", False, False),
):
    check_if(f"post-feedback job if: {lbl}", post_if, _ctx(cancelled=canc, ok=(res == "success"), needs=_need(res, started=started, trf=trf)), want)

post_review = find_step(post_steps, name="Post PR review")
post_empty = find_step(post_steps, name="Post empty-scope skip notice")
post_timeout = find_step(post_steps, name="Post timeout notice")
for name_s, st in (("Post PR review", post_review), ("Post empty-scope skip notice", post_empty), ("Post timeout notice", post_timeout)):
    check(f"post-feedback has {name_s} step", isinstance(st, dict))

if isinstance(post_review, dict):
    for lbl, res, trf, emp, ok_v, want in (
        ("success + non-empty scope", "success", "", "", True, True),
        ("failure + test_requirements_failed=true", "failure", "true", "", True, True),
        ("failure without test_requirements_failed", "failure", "", "", True, False),
        ("success + empty_scope=true", "success", "", "true", True, False),
        ("failure + test_requirements_failed=true + empty_scope=true", "failure", "true", "true", True, False),
        ("timeout (cancelled)", "cancelled", "", "", True, False),
        ("prior step failed / cancelled", "success", "", "", False, False),
    ):
        check_if(f"Post PR review if: {lbl}", str(post_review.get("if", "")), _ctx(ok=ok_v, needs=_need(res, empty=emp, trf=trf)), want)

if isinstance(post_empty, dict):
    for lbl, res, trf, emp, want in (
        ("success + empty_scope=true", "success", "", "true", True),
        ("success + non-empty scope", "success", "", "", False),
        ("failure + test_requirements_failed=true + empty_scope=true", "failure", "true", "true", False),
        ("timeout (cancelled)", "cancelled", "", "true", False),
    ):
        check_if(f"Post empty-scope skip notice if: {lbl}", str(post_empty.get("if", "")), _ctx(needs=_need(res, empty=emp, trf=trf)), want)

if isinstance(post_timeout, dict):
    for lbl, res, started, trf, ok_v, want in (
        ("timeout (cancelled + started=true)", "cancelled", "true", "", True, True),
        ("prior step failed (Harden-Runner failure)", "cancelled", "true", "", False, False),
        ("failure + test_requirements_failed=true", "failure", "true", "true", True, False),
        ("success", "success", "true", "", True, False),
        ("started empty", "cancelled", "", "", True, False),
    ):
        check_if(f"Post timeout notice if: {lbl}", str(post_timeout.get("if", "")), _ctx(ok=ok_v, needs=_need(res, started=started, trf=trf)), want)

graphify_step = find_step(review_steps, name="Require graphify use")
extract_step = find_step(review_steps, name="Extract and validate Claude review")
check_tests = find_step(review_steps, name="Check Test Requirements")

if isinstance(graphify_step, dict):
    for lbl, ok_v, emp, pri, ret, want in (
        ("primary success", True, "", "success", "skipped", True),
        ("retry success", True, "", "failure", "success", True),
        ("prior step failed (success()=False)", False, "", "success", "skipped", False),
        ("empty_scope=true", True, "true", "skipped", "skipped", False),
        ("neither review succeeded", True, "", "failure", "failure", False),
    ):
        st_map = {"context": {"outputs": {"empty_scope": emp}}, "claude-review": {"outcome": pri}, "claude-review-retry": {"outcome": ret}}
        check_if(f"Require graphify use if: {lbl}", str(graphify_step.get("if", "")), _ctx(ok=ok_v, steps=st_map), want)

if isinstance(extract_step, dict):
    for lbl, ok_v, emp, pri, ret, go, gv, want in (
        ("primary success + graphify used", True, "", "success", "skipped", "success", "used", True),
        ("retry success + graphify skipped", True, "", "failure", "success", "success", "skipped", True),
        ("prior helper failed (success()=False)", False, "", "success", "skipped", "success", "used", False),
        ("graphify verdict=unused", True, "", "success", "skipped", "success", "unused", False),
        ("graphify outcome=failure", False, "", "success", "skipped", "failure", "error", False),
        ("empty_scope=true", True, "true", "skipped", "skipped", "skipped", "", False),
    ):
        st_map = {
            "context": {"outputs": {"empty_scope": emp}},
            "claude-review": {"outcome": pri},
            "claude-review-retry": {"outcome": ret},
            "graphify-use": {"outcome": go, "outputs": {"verdict": gv}},
        }
        check_if(f"Extract and validate Claude review if: {lbl}", str(extract_step.get("if", "")), _ctx(ok=ok_v, steps=st_map), want)

if isinstance(check_tests, dict):
    for lbl, req_t, emp, ex_o, ok_v, want in (
        ("require_tests=true + extract-review success", True, "", "success", True, True),
        ("extract-review failed", True, "", "failure", False, False),
        ("extract-review skipped", True, "", "skipped", True, False),
        ("require_tests=false", False, "", "success", True, False),
        ("empty_scope=true", True, "true", "skipped", True, False),
    ):
        st_map = {"context": {"outputs": {"empty_scope": emp}}, "extract-review": {"outcome": ex_o}}
        check_if(f"Check Test Requirements if: {lbl}", str(check_tests.get("if", "")), _ctx(ok=ok_v, steps=st_map, inputs={"require_tests": req_t}), want)

denials_step = find_step(review_steps, name="Log permission-denials diagnostics")
if isinstance(denials_step, dict):
    den_if, den_env, den_run = str(denials_step.get("if", "")), denials_step.get("env") or {}, denials_step.get("run") or ""
    check("Log permission-denials diagnostics if: uses always() && !cancelled()", "always()" in den_if and "!cancelled()" in den_if)
    for lbl, canc, emp, pri, ref, ret, ex_o, want in (
        ("extract-review failure", False, "", "success", "", "skipped", "failure", True),
        ("unrecovered claude-review failure", False, "", "failure", "false", "skipped", "skipped", True),
        ("claude-review-retry failure", False, "", "failure", "true", "failure", "skipped", True),
        ("recovered retry + extract success", False, "", "failure", "true", "success", "success", False),
        ("clean success", False, "", "success", "", "skipped", "success", False),
        ("empty_scope=true", False, "true", "skipped", "", "skipped", "skipped", False),
        ("run cancelled", True, "", "success", "", "skipped", "failure", False),
    ):
        failed = (ex_o == "failure") or (ret == "failure") or (pri == "failure" and ref != "true")
        st_map = {"context": {"outputs": {"empty_scope": emp}}, "claude-review": {"outcome": pri}, "refusal-check": {"outputs": {"refused": ref}}, "claude-review-retry": {"outcome": ret}, "extract-review": {"outcome": ex_o}}
        check_if(f"Log permission-denials diagnostics if: {lbl}", den_if, _ctx(cancelled=canc, ok=not failed, steps=st_map), want)
    check("Log permission-denials diagnostics selects EXEC_FILE via RETRY_OUTCOME != 'skipped'", "EXEC_FILE" not in den_env and den_env.get("RETRY_OUTCOME") == "${{ steps.claude-review-retry.outcome }}" and '"$RETRY_OUTCOME" != "skipped"' in den_run)

# Extract real step bodies for behavioral Sections 4 and 5
extracted = {
    "post-pr-review.js": ((post_review or {}).get("with") or {}).get("script") or "",
    "build-context.sh": (find_step(review_steps, step_id="context") or {}).get("run") or "",
    "fetch-meta-step.sh": (fm_step or {}).get("run") or "",
    "check-tests.sh": (check_tests or {}).get("run") or "",
    "extract-review.sh": (extract_step or {}).get("run") or "",
}
for fname, body in extracted.items():
    check(f"extracted non-empty {fname}", bool(body), "non-empty", "empty")
    if body:
        (out / fname).write_text(body, encoding="utf-8")
PY

while IFS=$'\t' read -r verdict name exp act; do
  if [ "$verdict" = "PASS" ]; then ok "$name"; else bad "$name" "$exp" "$act"; fi
done < "$WORKDIR/static.tsv"

section "Syntax checks on extracted workflow blocks and helper scripts"
for sh_name in build-context.sh fetch-meta-step.sh check-tests.sh extract-review.sh; do
  if [ -s "$EXTRACT/$sh_name" ] && bash -n "$EXTRACT/$sh_name" 2>"$WORKDIR/$sh_name.syn"; then
    ok "bash -n $sh_name"
  else
    bad "bash -n $sh_name" "clean parse" "$(cat "$WORKDIR/$sh_name.syn" 2>/dev/null || echo missing)"
  fi
done
if [ -s "$FETCH_META_SCRIPT" ] && bash -n "$FETCH_META_SCRIPT" 2>"$WORKDIR/fetch-meta-helper.syn"; then
  ok "bash -n fetch-pr-metadata.sh"
else
  bad "bash -n fetch-pr-metadata.sh" "clean parse" "$(cat "$WORKDIR/fetch-meta-helper.syn" 2>/dev/null || echo missing)"
fi
if [ -s "$EXTRACT/post-pr-review.js" ]; then
  { printf 'async function __check(github, context, core) {\n'; cat "$EXTRACT/post-pr-review.js"; printf '\n}\n'; } > "$WORKDIR/post-check.js"
  if node --check "$WORKDIR/post-check.js" 2>"$WORKDIR/post-js.syn"; then ok "node --check post-pr-review.js"; else bad "node --check post-pr-review.js" "clean parse" "$(cat "$WORKDIR/post-js.syn")"; fi
fi

# ── 2. Behavioral tests on extract-claude-review.sh ──────────────────────────
section "2. Behavioral tests — extract-claude-review.sh"

CANARY='Untrusted-Canary-String-9f3a'
INIT='{"type":"system","subtype":"init"}'
SYS_REFUSAL='{"type":"system","subtype":"model_refusal_no_fallback"}'
ASST_REFUSAL='{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"refusal","content":[{"type":"text","text":"Refused."}]}}'
ASST_RECOVERED='{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Recovered."}]}}'
SUB_TURN='{"type":"assistant","parent_tool_use_id":"toolu_sub_1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Subagent text"}]}}'

EXTRACT_OUT="$WORKDIR/extract.md"
EXTRACT_STDOUT="$WORKDIR/extract.stdout"
EXTRACT_STDERR="$WORKDIR/extract.stderr"
EXTRACT_RC=0

write_result_json() { # write_result_json <path> <result_text>
  python3 -B -c 'import json,sys; json.dump([{"type":"system","subtype":"init"},{"type":"result","subtype":"success","is_error":False,"stop_reason":"end_turn","result":sys.argv[2]}], open(sys.argv[1],"w",encoding="utf-8"))' "$1" "$2"
}

write_blocks_json() { # write_blocks_json <path> <block1> [<block2> ...]
  python3 -B -c 'import json,sys; json.dump([{"type":"system","subtype":"init"},{"type":"assistant","parent_tool_use_id":None,"message":{"stop_reason":"end_turn","content":[{"type":"text","text":t} for t in sys.argv[2:]]}},{"type":"result","subtype":"success","is_error":False,"stop_reason":"end_turn","result":""}], open(sys.argv[1],"w",encoding="utf-8"))' "$@"
}

run_extract() { # run_extract <exec_file> [extra env...]
  local exec_file="$1"; shift
  rm -f -- "$EXTRACT_OUT" "$EXTRACT_STDOUT" "$EXTRACT_STDERR"
  env EXEC_FILE="$exec_file" DEST="$EXTRACT_OUT" "$@" "$BASH" "$EXTRACT_SCRIPT" > "$EXTRACT_STDOUT" 2> "$EXTRACT_STDERR"
  EXTRACT_RC=$?
}

assert_extract_ok() { # assert_extract_ok <label> <expected_text>
  local actual=""; [ -f "$EXTRACT_OUT" ] && actual="$(cat "$EXTRACT_OUT")"
  if [ "$EXTRACT_RC" -eq 0 ] && [ ! -s "$EXTRACT_STDOUT" ] && [ ! -s "$EXTRACT_STDERR" ] && [ "$actual" = "$2" ]; then
    ok "$1"
  else
    bad "$1" "rc=0 quiet body=[$2]" "rc=$EXTRACT_RC stdout=[$(cat "$EXTRACT_STDOUT")] stderr=[$(cat "$EXTRACT_STDERR")] body=[$actual]"
  fi
}

assert_extract_fail() { # assert_extract_fail <label> [stderr_substr] [extra_forbidden]
  local label="$1" want_err="${2:-}" extra_forbid="${3:-}" bad_info=""
  [ "$EXTRACT_RC" -eq 0 ] && bad_info="rc=0"
  [ -e "$EXTRACT_OUT" ] && bad_info="$bad_info dest-written"
  grep -F -q -- "$CANARY" "$EXTRACT_STDOUT" "$EXTRACT_STDERR" 2>/dev/null && bad_info="$bad_info canary-leaked"
  [ -n "$extra_forbid" ] && grep -F -q -- "$extra_forbid" "$EXTRACT_STDOUT" "$EXTRACT_STDERR" 2>/dev/null && bad_info="$bad_info secret-leaked"
  [ -n "$want_err" ] && ! grep -F -q -- "$want_err" "$EXTRACT_STDERR" 2>/dev/null && bad_info="$bad_info stderr=[$(cat "$EXTRACT_STDERR")]"
  if [ -z "$bad_info" ]; then ok "$label"; else bad "$label" "non-zero, no DEST, no leak${want_err:+, stderr~$want_err}" "$bad_info"; fi
}

# 2.1 Happy path & custom prompt heading
write_result_json "$WORKDIR/ex-happy.json" $'## Claude Review\n\nNo critical issues — LGTM pending human review.'
run_extract "$WORKDIR/ex-happy.json"
assert_extract_ok "happy path: default ## Claude Review heading extracted silently" $'## Claude Review\n\nNo critical issues — LGTM pending human review.'

write_result_json "$WORKDIR/ex-custom.json" $'## Summary\n\nCustom prompt review output.'
run_extract "$WORKDIR/ex-custom.json"
assert_extract_ok "custom prompt heading preserved without requiring ## Claude Review" $'## Summary\n\nCustom prompt review output.'

# 2.2 Fallback to last main-session assistant (empty result, omitted result, plain-string content)
printf '[%s,{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"tool_use","content":[{"type":"text","text":"Earlier"}]}},{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"end_turn","content":[{"type":"text","text":"## Claude Review"},{"type":"text","text":"Final fallback body."}]}},%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":""}]' "$INIT" "$SUB_TURN" > "$WORKDIR/ex-fb-empty.json"
run_extract "$WORKDIR/ex-fb-empty.json"
assert_extract_ok "fallback: empty result uses last main-session assistant text and ignores subagent" $'## Claude Review\nFinal fallback body.'

printf '[%s,{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Fallback when result omitted."}]}},%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn"}]' "$INIT" "$SUB_TURN" > "$WORKDIR/ex-fb-missing.json"
run_extract "$WORKDIR/ex-fb-missing.json"
assert_extract_ok "fallback: missing result field uses last main-session assistant text" 'Fallback when result omitted.'

printf '[%s,{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"tool_use","content":[{"type":"text","text":"Earlier"}]}},{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"end_turn","content":"## Custom\\n\\nPlain string assistant response."}},%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":""}]' "$INIT" "$SUB_TURN" > "$WORKDIR/ex-fb-plain.json"
run_extract "$WORKDIR/ex-fb-plain.json"
assert_extract_ok "fallback: plain-string content on latest main-session assistant succeeds" $'## Custom\n\nPlain string assistant response.'

# 2.3 Fallback negative: latest main-session assistant lacks text (must NOT pull stale narration)
stale_rows=(
  'tool_use-only|{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_1","name":"Read","input":{"file_path":"a.go"}}]}}'
  'malformed non-dict message|{"type":"assistant","parent_tool_use_id":null,"message":"bad"}'
  'non-list non-str content|{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"end_turn","content":123}}'
  'empty content list|{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"end_turn","content":[]}}'
)
idx=0
for row in "${stale_rows[@]}"; do
  idx=$((idx + 1))
  printf '[%s,{"type":"assistant","parent_tool_use_id":null,"message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STALE NARRATION %s"}]}},%s,%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":""}]' \
    "$INIT" "$CANARY" "${row#*|}" "$SUB_TURN" > "$WORKDIR/ex-stale-$idx.json"
  run_extract "$WORKDIR/ex-stale-$idx.json"
  assert_extract_fail "fallback: ${row%%|*} fails without leaking stale narration"
done

# 2.4 Recovered refusals do NOT false-reject
for rec_row in "system_refusal|$SYS_REFUSAL" "assistant_refusal|$ASST_REFUSAL"; do
  printf '[%s,%s,%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"## Claude Review\\n\\nRecovered cleanly."}]' \
    "$INIT" "${rec_row#*|}" "$ASST_RECOVERED" > "$WORKDIR/ex-rec-${rec_row%%|*}.json"
  run_extract "$WORKDIR/ex-rec-${rec_row%%|*}.json"
  assert_extract_ok "recovered ${rec_row%%|*} followed by later main-session turn succeeds" $'## Claude Review\n\nRecovered cleanly.'
done

# 2.5 Failure cases & stale DEST cleanup
run_extract "$WORKDIR/does-not-exist.json"
assert_extract_fail "failure: missing EXEC_FILE"

printf '[]' > "$WORKDIR/ex-unreadable.json"
if [ "$(id -u)" -ne 0 ]; then
  chmod 000 "$WORKDIR/ex-unreadable.json"; run_extract "$WORKDIR/ex-unreadable.json"; chmod 600 "$WORKDIR/ex-unreadable.json"
  assert_extract_fail "failure: unreadable EXEC_FILE"
else
  run_extract "$WORKDIR"; assert_extract_fail "failure: non-file directory EXEC_FILE"
fi

fail_cases=(
  "empty file||"
  "invalid JSON|[{\"broken\":\"$CANARY\"|"
  "non-array JSON|{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$CANARY\"}|"
  "array with no result entry|[$INIT,{\"type\":\"assistant\",\"parent_tool_use_id\":null,\"message\":{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"$CANARY\"}]}}]|"
  "is_error true with subtype success|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"$CANARY\"}]|"
  "is_error omitted with subtype success|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"$CANARY\"}]|"
  "is_error string true|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":\"true\",\"result\":\"$CANARY\"}]|"
  "is_error string false|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":\"false\",\"result\":\"$CANARY\"}]|"
  "subtype error_max_turns|[$INIT,{\"type\":\"result\",\"subtype\":\"error_max_turns\",\"is_error\":false,\"result\":\"$CANARY\"}]|subtype=error_max_turns"
  "subtype error_during_execution|[$INIT,{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"result\":\"$CANARY\"}]|subtype=error_during_execution"
  "unrecognized subtype with workflow command|[$INIT,{\"type\":\"result\",\"subtype\":\"bad\\n::error::$CANARY\",\"is_error\":false,\"result\":\"$CANARY\"}]|subtype=unrecognized"
  "result stop_reason refusal on success|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"stop_reason\":\"refusal\",\"result\":\"$CANARY\"}]|"
  "session-ending system refusal before result|[$INIT,$SYS_REFUSAL,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$CANARY\"}]|"
  "session-ending main assistant refusal before result|[$INIT,$ASST_REFUSAL,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$CANARY\"}]|"
  "refusal followed only by subagent turn|[$INIT,$ASST_REFUSAL,$SUB_TURN,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$CANARY\"}]|"
  "empty review text|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"\"}]|"
  "whitespace-only review text|[$INIT,{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"   \\n\\t  \"}]|"
)
idx=0
for row in "${fail_cases[@]}"; do
  idx=$((idx + 1))
  f_label="${row%%|*}"; f_rest="${row#*|}"; f_payload="${f_rest%|*}"; f_want_err="${f_rest##*|}"
  printf '%s' "$f_payload" > "$WORKDIR/ex-fail-$idx.json"
  run_extract "$WORKDIR/ex-fail-$idx.json"
  assert_extract_fail "failure: $f_label" "$f_want_err"
done

printf '[%s,{"type":"result","subtype":"success","is_error":true,"result":"%s"}]' "$INIT" "$CANARY" > "$WORKDIR/ex-stale-dest.json"
for stale_row in "missing EXEC_FILE|$WORKDIR/does-not-exist.json" "is_error:true|$WORKDIR/ex-stale-dest.json"; do
  printf 'stale prior review\n' > "$EXTRACT_OUT"
  rm -f -- "$EXTRACT_STDOUT" "$EXTRACT_STDERR"
  env EXEC_FILE="${stale_row#*|}" DEST="$EXTRACT_OUT" "$BASH" "$EXTRACT_SCRIPT" > "$EXTRACT_STDOUT" 2> "$EXTRACT_STDERR"
  EXTRACT_RC=$?
  assert_extract_fail "stale DEST deleted on failure (${stale_row%%|*})"
done

# 2.6 Secret redaction, split-secret regressions, and boundary-straddling truncation
SYN_EXACT_ANT="exact-ant-secret-marker-771"
SYN_EXACT_GH="exact-gh-secret-marker-882"
SYN_PAT_ANT="$(printf '%s%s%s' 'sk-' 'ant-' 'test0123456789abcdefghij')"
SYN_PAT_GHS="$(printf '%s%s' 'ghs_' '0123456789abcdefghijklmnopqrstuvwxyz')"
SYN_PAT_GHS_LONG="$(printf '%s%s%s' 'ghs_' '0123456789abcdefghijklmnopqrstuvwxyz_' 'ABCDEFGHIJKLMNOPQRSTUV1')"
SYN_PAT_GPAT="$(printf '%s%s' 'github_pat_' '0123456789abcdefghijkl')"

write_result_json "$WORKDIR/ex-redact.json" \
  "$(printf '## Claude Review\nexact1=%s exact2=%s pat1=%s pat2=%s pat2_long=%s pat3=%s' \
    "$SYN_EXACT_ANT" "$SYN_EXACT_GH" "$SYN_PAT_ANT" "$SYN_PAT_GHS" "$SYN_PAT_GHS_LONG" "$SYN_PAT_GPAT")"
run_extract "$WORKDIR/ex-redact.json" REDACT_ANTHROPIC_KEY="$SYN_EXACT_ANT" REDACT_GITHUB_TOKEN="$SYN_EXACT_GH"
assert_extract_ok "redaction: exact env secrets and standard/widened token patterns replaced with [REDACTED]" \
  $'## Claude Review\nexact1=[REDACTED] exact2=[REDACTED] pat1=[REDACTED] pat2=[REDACTED] pat2_long=[REDACTED] pat3=[REDACTED]'

# Cross-block split-token fail-closed checks (has_cross_block_token) and positive guards
rep() { printf "%${2}s" '' | tr ' ' "$1"; }
assert_blocks_fail() {
  local f="$WORKDIR/ex-blk-$1.json" lbl="$2"; shift 2
  write_blocks_json "$f" "$@"; run_extract "$f"; assert_extract_fail "$lbl" "split token"
}
assert_blocks_ok() {
  local f="$WORKDIR/ex-blk-$1.json" lbl="$2" want="$3"; shift 3
  write_blocks_json "$f" "$@"; run_extract "$f"; assert_extract_ok "$lbl" "$want"
}

assert_blocks_fail sk-2 "split token: sk-ant- across 2 adjacent blocks fails closed" \
  "foo" "$(printf '%s%s%s' 'sk-' 'ant-' "$(rep A 20)")" "$(rep B 19)"
assert_blocks_fail sk-empty "split token: sk-ant- across intervening empty block fails closed" \
  "foo" "$(printf '%s%s%s' 'sk-' 'ant-' "$(rep A 12)")" "" "$(rep B 12)"
assert_blocks_fail wb-gpat "split token: github_pat_ following word-ending preceding block fails closed" \
  "Found token" "$(printf '%s%s' 'github_pat_' '0123456789')" "abcdefghijkl"
assert_blocks_fail wb-ghs "split token: ghs_ following word-ending preceding block fails closed" \
  "Token" "$(printf '%s%s' 'ghs_' '0123456789abcdef')" "0123456789abcdefghij"
assert_blocks_fail ov-ghp "split token: overflow-style split ghp_ with trailing Done fails closed" \
  "Token" "$(printf '%s%s' 'ghp_' "$(rep A 20)")" "$(rep B 230)" "Done"
SH_GHP="$(printf '%s%s%s' 'not_a_' 'ghp_' '1234567890')"
assert_blocks_fail sh-ghs "split token: fake-prefix shadowed split ghs_ fails closed" \
  "$SH_GHP" "$(printf '%s%s' 'ghs_' '0123456789abcdef')" "0123456789abcdefghij"

WB_NO_MATCH_P1="$(printf '%s%s%s' 'not_a_' 'github_pat_' '0123456789')"
assert_blocks_ok wb-nomatch "cross-block FP guard: same-block word prefix before github_pat_ stays untouched" "${WB_NO_MATCH_P1}"$'\nabcdefghijkl' \
  "$WB_NO_MATCH_P1" "abcdefghijkl"
write_blocks_json "$WORKDIR/ex-blk-live-gh.json" "Token" "$SYN_PAT_GHS" "Done"
run_extract "$WORKDIR/ex-blk-live-gh.json" REDACT_GITHUB_TOKEN="$SYN_PAT_GHS"
assert_extract_ok "cross-block FP guard: intact live REDACT_GITHUB_TOKEN before Done pre-redacts cleanly" $'Token\n[REDACTED]\nDone'

# Live runner secret split across blocks OR across newline/whitespace fails closed
write_blocks_json "$WORKDIR/ex-split-live-blocks.json" "Leak exact-ant-secret" "-marker-771 end"
run_extract "$WORKDIR/ex-split-live-blocks.json" REDACT_ANTHROPIC_KEY="$SYN_EXACT_ANT"
assert_extract_fail "split live REDACT_ANTHROPIC_KEY across adjacent text blocks fails closed" "split secret" "$SYN_EXACT_ANT"

write_result_json "$WORKDIR/ex-split-live-nl.json" $'## Review\nexact-gh-secret\n-marker-882'
run_extract "$WORKDIR/ex-split-live-nl.json" REDACT_GITHUB_TOKEN="$SYN_EXACT_GH"
assert_extract_fail "split live REDACT_GITHUB_TOKEN across newline fails closed" "split secret" "$SYN_EXACT_GH"

write_result_json "$WORKDIR/ex-split-live-ws.json" "Review exact-ant-secret -marker-771 tail"
run_extract "$WORKDIR/ex-split-live-ws.json" REDACT_ANTHROPIC_KEY="$SYN_EXACT_ANT"
assert_extract_fail "split live REDACT_ANTHROPIC_KEY across whitespace fails closed" "split secret" "$SYN_EXACT_ANT"

# Intact live runner secret redacts cleanly (no false split-secret rejection)
write_result_json "$WORKDIR/ex-intact-live.json" "Review intact $SYN_EXACT_ANT and $SYN_EXACT_GH done."
run_extract "$WORKDIR/ex-intact-live.json" REDACT_ANTHROPIC_KEY="$SYN_EXACT_ANT" REDACT_GITHUB_TOKEN="$SYN_EXACT_GH"
assert_extract_ok "intact live runner secrets redact cleanly without false split-secret rejection" "Review intact [REDACTED] and [REDACTED] done."

# Benign prose mentioning `sk-ant-` across a newline remains untouched
BENIGN_PROSE="$(printf 'Check \x60%s%s\x60\nprefix handling in parser.' 'sk-' 'ant-')"
write_result_json "$WORKDIR/ex-benign-prose.json" "$BENIGN_PROSE"
run_extract "$WORKDIR/ex-benign-prose.json" REDACT_ANTHROPIC_KEY="$SYN_EXACT_ANT"
assert_extract_ok "benign prose mentioning sk-ant- across newline stays untouched" "$BENIGN_PROSE"

# Boundary-straddling secret redacted BEFORE truncation (notice=64 chars -> 56-char prefix at MAX_CHARS=120)
PAD_A="$(printf '%46s' '' | tr ' ' 'A')"
PAD_Z="$(printf '%120s' '' | tr ' ' 'Z')"
write_result_json "$WORKDIR/ex-straddle-pat.json" "${PAD_A}${SYN_PAT_ANT} ${PAD_Z}"
write_result_json "$WORKDIR/ex-straddle-exact.json" "${PAD_A}${SYN_EXACT_ANT} ${PAD_Z}"

assert_straddle_redacted() {
  local res
  res="$(python3 -B -c 'import pathlib,sys; t=pathlib.Path(sys.argv[1]).read_text("utf-8"); s,n=sys.argv[2],int(sys.argv[3]); print("OK" if s[:n] not in t and s not in t and len(t)<=120 and t.endswith("*Review truncated to fit the GitHub PR review size limit.*") else f"FAIL len={len(t)} t={t!r}")' "$EXTRACT_OUT" "$2" "$3")"
  if [ "$EXTRACT_RC" -eq 0 ] && [ "$res" = "OK" ]; then ok "$1"; else bad "$1" "rc=0 OK" "rc=$EXTRACT_RC $res"; fi
}
run_extract "$WORKDIR/ex-straddle-pat.json" MAX_CHARS=120 MAX_BYTES=120000
assert_straddle_redacted "redaction before truncation: pattern secret straddling cut leaves zero prefix" "$SYN_PAT_ANT" 6
run_extract "$WORKDIR/ex-straddle-exact.json" REDACT_ANTHROPIC_KEY="$SYN_EXACT_ANT" MAX_CHARS=120 MAX_BYTES=120000
assert_straddle_redacted "redaction before truncation: exact env secret straddling cut leaves zero prefix" "$SYN_EXACT_ANT" 8

# 2.7 Dual truncation: ASCII > MAX_CHARS and multi-byte UTF-8 > MAX_BYTES
write_result_json "$WORKDIR/ex-trunc-ascii.json" "$(printf '%300s' '' | tr ' ' 'x')"
run_extract "$WORKDIR/ex-trunc-ascii.json" MAX_CHARS=120 MAX_BYTES=120000
res="$(python3 -B -c 'import pathlib,sys; N="\n\n---\n*Review truncated to fit the GitHub PR review size limit.*"; t=pathlib.Path(sys.argv[1]).read_text("utf-8"); print("OK" if len(t)<=120 and t.endswith(N) and t[:-len(N)]=="x"*(120-len(N)) else f"FAIL len={len(t)}")' "$EXTRACT_OUT")"
if [ "$EXTRACT_RC" -eq 0 ] && [ "$res" = "OK" ]; then ok "truncation: ASCII body > MAX_CHARS truncated cleanly"; else bad "truncation: ASCII body > MAX_CHARS truncated cleanly" "rc=0 OK" "rc=$EXTRACT_RC $res"; fi

python3 -B -c 'import json,sys; json.dump([{"type":"system","subtype":"init"},{"type":"result","subtype":"success","is_error":False,"result":"\U0001f600"*50}], open(sys.argv[1],"w",encoding="utf-8"))' "$WORKDIR/ex-trunc-utf8.json"
run_extract "$WORKDIR/ex-trunc-utf8.json" MAX_CHARS=500 MAX_BYTES=119
res="$(python3 -B -c 'import pathlib,sys; N="\n\n---\n*Review truncated to fit the GitHub PR review size limit.*"; r=pathlib.Path(sys.argv[1]).read_bytes(); t=r.decode("utf-8","strict"); print("OK" if "\ufffd" not in t and len(r)<=119 and len(t)<=500 and t.endswith(N) and t[:-len(N)]=="\U0001f600"*13 else f"FAIL b={len(r)} c={len(t)}")' "$EXTRACT_OUT" 2>&1)"
if [ "$EXTRACT_RC" -eq 0 ] && [ "$res" = "OK" ]; then ok "truncation: multi-byte UTF-8 > MAX_BYTES truncated on clean codepoint boundary"; else bad "truncation: multi-byte UTF-8 > MAX_BYTES truncated on clean codepoint boundary" "rc=0 OK" "rc=$EXTRACT_RC $res"; fi

# 2.8 Lone UTF-16 surrogates: low surrogate normalized to valid strict UTF-8; high surrogate fails closed
printf '[%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"Review \\udc00 end"}]' "$INIT" > "$WORKDIR/ex-surrogate-low.json"
run_extract "$WORKDIR/ex-surrogate-low.json"
res="missing DEST"
if [ -f "$EXTRACT_OUT" ]; then
  res="$(python3 -B -c 'import pathlib,sys; r=pathlib.Path(sys.argv[1]).read_bytes(); t=r.decode("utf-8","strict"); print("OK" if t=="Review ? end" else repr(t))' "$EXTRACT_OUT" 2>&1)"
fi
if [ "$EXTRACT_RC" -eq 0 ] && [ ! -s "$EXTRACT_STDOUT" ] && [ ! -s "$EXTRACT_STDERR" ] && [ "$res" = "OK" ]; then
  ok "normalization: lone low UTF-16 surrogate produces valid strict UTF-8 (Review ? end)"
else
  bad "normalization: lone low UTF-16 surrogate produces valid strict UTF-8 (Review ? end)" "rc=0 quiet 'Review ? end'" "rc=$EXTRACT_RC $res err=[$(cat "$EXTRACT_STDERR")]"
fi
printf '[%s,{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"Review \\ud800 %s"}]' "$INIT" "$CANARY" > "$WORKDIR/ex-surrogate-high.json"
run_extract "$WORKDIR/ex-surrogate-high.json"
assert_extract_fail "normalization: lone high UTF-16 surrogate fails closed at classifier"

# ── 3. Behavioral tests on log-claude-denials.sh ─────────────────────────────
section "3. Behavioral tests — log-claude-denials.sh"

DENY_OUT="$WORKDIR/deny.out"; DENY_ERR="$WORKDIR/deny.err"; DENY_RC=0
run_denials() { rm -f -- "$DENY_OUT" "$DENY_ERR"; env "$@" "$BASH" "$DENIALS_SCRIPT" > "$DENY_OUT" 2> "$DENY_ERR"; DENY_RC=$?; }
assert_denials() {
  local act; act="$(cat "$DENY_OUT")"
  if [ "$DENY_RC" -eq 0 ] && [ ! -s "$DENY_ERR" ] && [ "$act" = "$2" ]; then ok "$1"; else bad "$1" "rc=0 [$2]" "rc=$DENY_RC err=[$(cat "$DENY_ERR")] out=[$act]"; fi
}

printf '[%s,{"type":"result","subtype":"success","permission_denials":[{"tool_name":"Bash"},{"tool_name":"Write"},{"tool_name":"Bash"}]}]' "$INIT" > "$WORKDIR/deny-multi.json"
run_denials EXEC_FILE="$WORKDIR/deny-multi.json"
assert_denials "valid permission_denials aggregates and sorts tool counts" "Claude permission denials (total=3): Bash=2, Write=1"

printf '[%s,{"type":"result","subtype":"success","permission_denials":[]}]' "$INIT" > "$WORKDIR/deny-empty.json"
printf '[%s,{"type":"result","subtype":"success"}]' "$INIT" > "$WORKDIR/deny-absent.json"
printf '{broken-json' > "$WORKDIR/deny-invalid.json"
printf '{"type":"result"}' > "$WORKDIR/deny-nonarray.json"
printf '[%s]' "$INIT" > "$WORKDIR/deny-noresult.json"

run_denials -u EXEC_FILE
assert_denials "unset EXEC_FILE reports unavailable and exits 0" "Claude permission denials: unavailable (execution_file missing or unreadable)"

for row in \
  "empty permission_denials array|$WORKDIR/deny-empty.json|Claude permission denials (total=0): none" \
  "absent permission_denials field|$WORKDIR/deny-absent.json|Claude permission denials (total=0): none" \
  "missing EXEC_FILE path|$WORKDIR/deny-missing.json|Claude permission denials: unavailable (execution_file missing or unreadable)" \
  "invalid JSON EXEC_FILE|$WORKDIR/deny-invalid.json|Claude permission denials: unavailable (execution_file missing or unreadable)" \
  "non-array JSON EXEC_FILE|$WORKDIR/deny-nonarray.json|Claude permission denials: unavailable (execution_file missing or unreadable)" \
  "valid array without result entry|$WORKDIR/deny-noresult.json|Claude permission denials: unavailable (no result entry)"; do
  d_label="${row%%|*}"; d_rest="${row#*|}"
  run_denials EXEC_FILE="${d_rest%%|*}"
  assert_denials "$d_label" "${d_rest#*|}"
done

python3 -B - "$WORKDIR/deny-sanitize.json" "$CANARY" <<'PY'
import json, sys
c = sys.argv[2]
json.dump([{"type": "system", "subtype": "init"}, {"type": "result", "subtype": "error_during_execution", "is_error": True, "result": f"r-{c}", "errors": [f"e-{c}"], "permission_denials": [
    {"tool_name": "::error::bad-cmd", "tool_input": {"cmd": f"1-{c}"}},
    {"tool_name": f"Bash\n::warning::{c}", "tool_input": f"2-{c}"},
    {"tool_name": "Bad Tool Name", "tool_input": f"3-{c}"},
    {"tool_name": "a" * 65, "tool_input": f"4-{c}"},
    {"tool_name": "Read", "tool_input": {"path": f"5-{c}"}},
]}], open(sys.argv[1], "w", encoding="utf-8"))
PY
run_denials EXEC_FILE="$WORKDIR/deny-sanitize.json"
if [ "$DENY_RC" -eq 0 ] && [ ! -s "$DENY_ERR" ] \
  && [ "$(cat "$DENY_OUT")" = "Claude permission denials (total=5): Read=1, unrecognized=4" ] \
  && ! grep -F -q -e "$CANARY" -e "::error::" -e "::warning::" "$DENY_OUT" "$DENY_ERR"; then
  ok "sanitization: invalid tool names map to unrecognized and canary never leaks"
else
  bad "sanitization: invalid tool names map to unrecognized and canary never leaks" "rc=0 Read=1, unrecognized=4" "rc=$DENY_RC out=[$(cat "$DENY_OUT")] err=[$(cat "$DENY_ERR")]"
fi

# ── 4. Behavioral tests on real extracted "Post PR review" JS block ──────────
section "4. Behavioral tests — extracted Post PR review github-script block"

cat > "$WORKDIR/run-post-review.mjs" <<'JS'
import fs from 'node:fs';
const [scriptPath, reportPath] = process.argv.slice(2);
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const calls = [], failures = [];
const github = { rest: { pulls: { async createReview(p) { calls.push(p); if (process.env.STUB_REJECT) throw new Error(process.env.STUB_REJECT); return { data: { id: 101 } }; } } } };
const core = { setFailed(m) { failures.push(String(m)); } };
const context = { repo: { owner: 'example-org', repo: 'example-repo' }, payload: { pull_request: { number: 42 } } };
try {
  await new AsyncFunction('github', 'context', 'core', fs.readFileSync(scriptPath, 'utf8'))(github, context, core);
} finally {
  fs.writeFileSync(reportPath, JSON.stringify({ calls, failures }), 'utf8');
}
JS

VALID_SHA='0123456789abcdef0123456789abcdef01234567'
NODE_REPORT="$WORKDIR/post-report.json"; NODE_LOG="$WORKDIR/post-node.log"; NODE_RC=0
run_post_js() { rm -f -- "$NODE_REPORT" "$NODE_LOG"; env "$@" node "$WORKDIR/run-post-review.mjs" "$EXTRACT/post-pr-review.js" "$NODE_REPORT" > "$NODE_LOG" 2>&1; NODE_RC=$?; }
assert_post_failed_only() {
  local r; r="$(python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); print("OK" if len(d["failures"])==1 and d["calls"]==[] else repr(d))' "$NODE_REPORT")"
  if [ "$NODE_RC" -eq 0 ] && [ "$r" = "OK" ]; then ok "$1"; else bad "$1" "rc=0 1 failure 0 calls" "rc=$NODE_RC $r"; fi
}

run_post_js CLAUDE_REVIEW=$'  ## Claude Review\n\nNo critical issues.  ' REVIEW_HEAD_SHA="$VALID_SHA"
res="$(python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); w={"owner":"example-org","repo":"example-repo","pull_number":42,"commit_id":sys.argv[2],"body":"## Claude Review\n\nNo critical issues.","event":"COMMENT"}; print("OK" if d["failures"]==[] and d["calls"]==[w] else repr(d))' "$NODE_REPORT" "$VALID_SHA")"
if [ "$NODE_RC" -eq 0 ] && [ "$res" = "OK" ]; then ok "Post PR review: valid body + 40-hex SHA calls createReview once with event=COMMENT"; else bad "Post PR review: valid body + 40-hex SHA calls createReview once with event=COMMENT" "rc=0 OK" "rc=$NODE_RC $res"; fi

for row in "empty|" "whitespace-only|   "$'\n\t'"  "; do
  run_post_js CLAUDE_REVIEW="${row#*|}" REVIEW_HEAD_SHA="$VALID_SHA"
  assert_post_failed_only "Post PR review: ${row%%|*} CLAUDE_REVIEW calls core.setFailed and skips createReview"
done

for row in "empty SHA|" "short SHA|abc1234" "non-hex 40-char SHA|0123456789abcdef0123456789abcdef0123456g" "41-char SHA|0123456789abcdef0123456789abcdef012345678"; do
  run_post_js CLAUDE_REVIEW="## Claude Review" REVIEW_HEAD_SHA="${row#*|}"
  assert_post_failed_only "Post PR review: ${row%%|*} calls core.setFailed and skips createReview"
done

for row in "HTTP 422|HttpError: 422 Unprocessable Entity" "HTTP 500|HttpError: 500 Internal Server Error"; do
  run_post_js CLAUDE_REVIEW="## Claude Review" REVIEW_HEAD_SHA="$VALID_SHA" STUB_REJECT="${row#*|}"
  res="$(python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); print("OK" if len(d["calls"])==1 else repr(d))' "$NODE_REPORT")"
  if [ "$NODE_RC" -ne 0 ] && [ "$res" = "OK" ] && grep -F -q -- "${row#*|}" "$NODE_LOG"; then
    ok "Post PR review: createReview ${row%%|*} rejection propagates loudly (non-zero)"
  else
    bad "Post PR review: createReview ${row%%|*} rejection propagates loudly (non-zero)" "non-zero 1 call" "rc=$NODE_RC $res log=[$(cat "$NODE_LOG")]"
  fi
done

# ── 5. Build review context, fetch-pr-metadata.sh, Check Tests, Extract ──────
section "5. Behavioral tests — Build review context, fetch-pr-metadata.sh, Check Test Requirements, Extract review"

# 5A-1: Extracted Build review context in a real temp git merge repo (no stub gh needed)
GIT_REPO="$WORKDIR/pr-repo"; mkdir -p "$GIT_REPO"
git -C "$GIT_REPO" init -q -b main
git -C "$GIT_REPO" config user.email "test@example.com"; git -C "$GIT_REPO" config user.name "Test User"
printf 'package main\nfunc main() {}\n' > "$GIT_REPO/main.go"
printf 'generated v1\n' > "$GIT_REPO/gen.out"
git -C "$GIT_REPO" add main.go gen.out && git -C "$GIT_REPO" commit -q -m "base"
git -C "$GIT_REPO" checkout -q -b feature
printf 'package main\nfunc main() { println("hi") }\n' > "$GIT_REPO/main.go"
printf 'generated v2\n' > "$GIT_REPO/gen.out"
git -C "$GIT_REPO" add main.go gen.out && git -C "$GIT_REPO" commit -q -m "pr head"
EXPECTED_HEAD_SHA="$(git -C "$GIT_REPO" rev-parse HEAD)"
git -C "$GIT_REPO" checkout -q main && git -C "$GIT_REPO" merge -q --no-ff feature -m "merge PR"

CTX_TEMP="$WORKDIR/ctx-temp"; CTX_OUT="$WORKDIR/ctx-gh-out"; CTX_LOG="$WORKDIR/ctx.log"
mkdir -p "$CTX_TEMP"

run_build_context() {
  : > "$CTX_OUT"
  ( cd "$GIT_REPO" || exit 1
    env RUNNER_TEMP="$CTX_TEMP" GITHUB_OUTPUT="$CTX_OUT" REVIEW_EXCLUDE_PATHSPECS="$1" \
      "$BASH" --noprofile --norc -eo pipefail "$EXTRACT/build-context.sh"
  ) > "$CTX_LOG" 2>&1
}

if run_build_context "gen.out"; then ctx_rc=0; else ctx_rc=$?; fi
ctx_res="$(python3 -B - "$GIT_REPO/.claude-review" "$CTX_OUT" "$EXPECTED_HEAD_SHA" <<'PY'
import pathlib, sys
d, gh, sha = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_text("utf-8"), sys.argv[3]
diff = (d / "pr.diff").read_text("utf-8") if (d / "pr.diff").is_file() else ""
chg = (d / "changed-files.txt").read_text("utf-8").splitlines() if (d / "changed-files.txt").is_file() else []
exc = (d / "excluded-paths.txt").read_text("utf-8").splitlines() if (d / "excluded-paths.txt").is_file() else []
ok = (
    f"head_sha={sha}" in gh and "empty_scope=true" not in gh
    and "main.go" in diff and "gen.out" not in diff
    and chg == ["main.go"] and exc == ["gen.out"]
    and not (d / "pr-metadata.json").exists()
)
print("OK" if ok else f"FAIL chg={chg!r} exc={exc!r} gh={gh!r}")
PY
)"
if [ "$ctx_rc" -eq 0 ] && [ "$ctx_res" = "OK" ]; then
  ok "Build review context: emits HEAD^2, scoped pr.diff/changed-files/excluded-paths, without writing pr-metadata.json"
else
  bad "Build review context: emits HEAD^2, scoped pr.diff/changed-files/excluded-paths, without writing pr-metadata.json" "rc=0 OK" "rc=$ctx_rc $ctx_res log=[$(cat "$CTX_LOG")]"
fi

if run_build_context $'main.go\ngen.out'; then emp_rc=0; else emp_rc=$?; fi
if [ "$emp_rc" -eq 0 ] && grep -F -q "empty_scope=true" "$CTX_OUT" && [ ! -s "$GIT_REPO/.claude-review/pr.diff" ]; then
  ok "Build review context: all-excluded PR sets empty_scope=true with empty pr.diff"
else
  bad "Build review context: all-excluded PR sets empty_scope=true with empty pr.diff" "rc=0 empty_scope=true empty diff" "rc=$emp_rc out=[$(cat "$CTX_OUT")]"
fi

# 5A-2: Extracted Fetch and sanitize PR metadata fallback when CHECKOUT_OK=failure
FM_WD="$WORKDIR/fm-fail-wd"; FM_DEST="$WORKDIR/fm-fail-out/pr-metadata.json"; FM_LOG="$WORKDIR/fm-fail.log"
mkdir -p "$FM_WD/_pw/.github/actions/stage-review-skills"
printf '#!/usr/bin/env bash\nexit 99\n' > "$FM_WD/_pw/.github/actions/stage-review-skills/fetch-pr-metadata.sh"
chmod +x "$FM_WD/_pw/.github/actions/stage-review-skills/fetch-pr-metadata.sh"
if ( cd "$FM_WD" && env CHECKOUT_OK=failure DEST="$FM_DEST" "$BASH" --noprofile --norc -eo pipefail "$EXTRACT/fetch-meta-step.sh" ) > "$FM_LOG" 2>&1; then fm_rc=0; else fm_rc=$?; fi
fm_res="$(python3 -B -c 'import json,pathlib,sys; p=pathlib.Path(sys.argv[1]); w={"title":"","body":"","author":{"login":""},"changedFiles":None,"additions":None,"deletions":None}; print("OK" if p.is_file() and json.loads(p.read_text("utf-8"))==w else repr(p.read_text("utf-8") if p.is_file() else "missing"))' "$FM_DEST")"
if [ "$fm_rc" -eq 0 ] && [ "$fm_res" = "OK" ] && grep -F -q "::warning::" "$FM_LOG"; then
  ok "Fetch and sanitize PR metadata: CHECKOUT_OK=failure ignores planted _pw script, warns, writes minimal empty JSON"
else
  bad "Fetch and sanitize PR metadata: CHECKOUT_OK=failure ignores planted _pw script, warns, writes minimal empty JSON" "rc=0 OK + ::warning::" "rc=$fm_rc $fm_res log=[$(cat "$FM_LOG")]"
fi

# 5A-3: Direct behavioral & CommonMark sanitizer tests on fetch-pr-metadata.sh
cat > "$WORKDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  case "${GH_VIEW_MODE:-ok}" in
    ok)      cat "$GH_META_FILE"; exit 0 ;;
    invalid) printf '{not-valid-json'; exit 0 ;;
    fail)    echo "gh: API error" >&2; exit 1 ;;
  esac
fi
echo "stub gh: unexpected: $*" >&2; exit 64
STUB
chmod +x "$WORKDIR/bin/gh"

META_DEST="$WORKDIR/meta-out/pr-metadata.json"; META_LOG="$WORKDIR/fetch-meta.log"
run_fetch_meta() {
  rm -f -- "$META_DEST"
  env -u GITHUB_EVENT_PATH PATH="$WORKDIR/bin:$PATH" GH_TOKEN=dummy REPO=example-org/example-repo PR_NUMBER=42 DEST="$META_DEST" "$@" \
    "$BASH" "$FETCH_META_SCRIPT" > "$META_LOG" 2>&1
}

python3 -B - "$WORKDIR/raw-meta.json" "$WORKDIR/raw-meta-partial.json" "$WORKDIR/event.json" "$WORKDIR/event-large.json" <<'PY'
import json, sys
json.dump({
    "title": "Fix parser<!-- hidden --> <!<x>-- nested -->\u200b\u200f\u202e\u034f\u180e\x07<<!--c-->script>body</script> bug",
    "body": (
        "Summary\r\n\tLink: <https://example.com/a?b=1&c=2>\n"
        "<!-- note <https://a.example/foo-->"
        "<custom role='a,b'>inner</custom>"
        "<!<b>-- nest --><<!--x-->img src=x>\u200b\x00\x1f "
        "if a < b and c > d: ok -> yes"
    ),
    "author": {"login": "octo\u200bcat<!--x-->"},
    "changedFiles": 1, "additions": 2, "deletions": 3,
}, open(sys.argv[1], "w", encoding="utf-8"))
json.dump({
    "title": "Partial API", "body": "Body text", "author": {},
    "changedFiles": 2, "additions": 4, "deletions": 1,
}, open(sys.argv[2], "w", encoding="utf-8"))
json.dump({
    "pull_request": {
        "title": "Env title<!-- c --><!<x>-- nest -->\u200b\u034f ok",
        "body": "Line 1\r\n<<!--c-->script>x</script>\u202e\x07Line 2",
        "user": {"login": "fallback-author"},
    }
}, open(sys.argv[3], "w", encoding="utf-8"))
json.dump({
    "pull_request": {
        "title": "Large UTF-8 PR",
        "body": ("\u6f22" * 50000) + "<!-- hidden -->" + ("a" * 20000),
        "user": {"login": "utf8-author"},
    }
}, open(sys.argv[4], "w", encoding="utf-8"))
PY

if run_fetch_meta GH_VIEW_MODE=ok GH_META_FILE="$WORKDIR/raw-meta.json"; then fm_ok_rc=0; else fm_ok_rc=$?; fi
fm_ok_res="$(python3 -B - "$META_DEST" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
if not p.is_file(): print("FAIL missing"); sys.exit(0)
m = json.loads(p.read_text("utf-8"))
all_s = m["title"] + "\n" + m["body"] + "\n" + m["author"]["login"]
leaks = [k for k in ("<!--", "-->", "<script", "</script", "<custom", "<img", "a.example/foo", "\u200b", "\u200f", "\u202e", "\u034f", "\u180e", "\x07", "\x00", "\x1f", "\r") if k in all_s]
ok = (
    not leaks and "Fix parser" in m["title"] and "bug" in m["title"]
    and "Summary\n\tLink: https://example.com/a?b=1&c=2\n" in m["body"]
    and "if a < b and c > d: ok -> yes" in m["body"]
    and m["author"]["login"] == "octocat"
    and (m["changedFiles"], m["additions"], m["deletions"]) == (1, 2, 3)
)
print("OK" if ok else f"FAIL leaks={leaks!r} m={m!r}")
PY
)"
if [ "$fm_ok_rc" -eq 0 ] && [ "$fm_ok_res" = "OK" ]; then
  ok "fetch-pr-metadata.sh: gh pr view ok sanitizes comments/tags/invisible chars, unwraps autolink, preserves counts"
else
  bad "fetch-pr-metadata.sh: gh pr view ok sanitizes comments/tags/invisible chars, unwraps autolink, preserves counts" "rc=0 OK" "rc=$fm_ok_rc $fm_ok_res log=[$(cat "$META_LOG")]"
fi

for fb_mode in fail invalid; do
  if run_fetch_meta GH_VIEW_MODE="$fb_mode" GH_META_FILE="$WORKDIR/raw-meta.json" GITHUB_EVENT_PATH="$WORKDIR/event.json"; then fb_rc=0; else fb_rc=$?; fi
  fb_res="$(python3 -B -c 'import json,pathlib,sys; p=pathlib.Path(sys.argv[1]); m=json.loads(p.read_text("utf-8")) if p.is_file() else {}; print("OK" if m.get("title")=="Env title ok" and m.get("body")=="Line 1\nxLine 2" and (m.get("author") or {}).get("login")=="fallback-author" and m.get("changedFiles") is None and m.get("additions") is None and m.get("deletions") is None else repr(m))' "$META_DEST")"
  if [ "$fb_rc" -eq 0 ] && [ "$fb_res" = "OK" ] && grep -F -q "::warning::" "$META_LOG"; then
    ok "fetch-pr-metadata.sh: gh pr view $fb_mode falls back cleanly to sanitized GITHUB_EVENT_PATH"
  else
    bad "fetch-pr-metadata.sh: gh pr view $fb_mode falls back cleanly to sanitized GITHUB_EVENT_PATH" "rc=0 OK + ::warning::" "rc=$fb_rc $fb_res"
  fi
done

if run_fetch_meta GH_VIEW_MODE=ok GH_META_FILE="$WORKDIR/raw-meta-partial.json" GITHUB_EVENT_PATH="$WORKDIR/event.json"; then pa_rc=0; else pa_rc=$?; fi
pa_res="$(python3 -B -c 'import json,pathlib,sys; m=json.loads(pathlib.Path(sys.argv[1]).read_text("utf-8")); print("OK" if m.get("title")=="Partial API" and m.get("body")=="Body text" and (m.get("author") or {}).get("login")=="fallback-author" and (m.get("changedFiles"),m.get("additions"),m.get("deletions"))==(2,4,1) else repr(m))' "$META_DEST" 2>&1)"
if [ "$pa_rc" -eq 0 ] && [ "$pa_res" = "OK" ]; then
  ok "fetch-pr-metadata.sh: partial API metadata missing author.login falls back to GITHUB_EVENT_PATH login"
else
  bad "fetch-pr-metadata.sh: partial API metadata missing author.login falls back to GITHUB_EVENT_PATH login" "rc=0 OK" "rc=$pa_rc $pa_res"
fi

if run_fetch_meta GH_VIEW_MODE=fail GH_META_FILE="$WORKDIR/raw-meta.json" GITHUB_EVENT_PATH="$WORKDIR/event-large.json"; then lg_rc=0; else lg_rc=$?; fi
lg_res="$(python3 -B -c 'import json,pathlib,sys; m=json.loads(pathlib.Path(sys.argv[1]).read_text("utf-8")); b=m.get("body",""); t=m.get("title"); want=("\u6f22"*50000)+("a"*(65536-50000-len("<!-- hidden -->"))); print("OK" if t=="Large UTF-8 PR" and b==want and len(b)<=65536 and "<!--" not in b and (m.get("author") or {}).get("login")=="utf8-author" else f"FAIL len={len(b)} title={t!r}")' "$META_DEST" 2>&1)"
if [ "$lg_rc" -eq 0 ] && [ "$lg_res" = "OK" ]; then
  ok "fetch-pr-metadata.sh: >131 KiB UTF-8 body via GITHUB_EVENT_PATH succeeds without E2BIG and caps at 65536 chars"
else
  bad "fetch-pr-metadata.sh: >131 KiB UTF-8 body via GITHUB_EVENT_PATH succeeds without E2BIG and caps at 65536 chars" "rc=0 OK" "rc=$lg_rc $lg_res"
fi

for ev_case in "unset|" "missing|$WORKDIR/no-such-event.json"; do
  ev_lbl="${ev_case%%|*}"; ev_val="${ev_case#*|}"
  if [ -n "$ev_val" ]; then
    run_fetch_meta GH_VIEW_MODE=fail GH_META_FILE="$WORKDIR/raw-meta.json" GITHUB_EVENT_PATH="$ev_val"; ev_rc=$?
  else
    run_fetch_meta GH_VIEW_MODE=fail GH_META_FILE="$WORKDIR/raw-meta.json"; ev_rc=$?
  fi
  ev_res="$(python3 -B -c 'import json,pathlib,sys; m=json.loads(pathlib.Path(sys.argv[1]).read_text("utf-8")); print("OK" if m.get("title")=="" and m.get("body")=="" and (m.get("author") or {}).get("login")=="" and m.get("changedFiles") is None else repr(m))' "$META_DEST" 2>&1)"
  if [ "$ev_rc" -eq 0 ] && [ "$ev_res" = "OK" ]; then
    ok "fetch-pr-metadata.sh: $ev_lbl GITHUB_EVENT_PATH fallback yields empty strings cleanly"
  else
    bad "fetch-pr-metadata.sh: $ev_lbl GITHUB_EVENT_PATH fallback yields empty strings cleanly" "rc=0 OK" "rc=$ev_rc $ev_res"
  fi
done

# CommonMark code-span/fence preservation, breakout guards, unclosed-HTML truncation, and 64 KiB perf (<5s each)
python3 -B - "$WORKDIR/bin:$PATH" "$WORKDIR/raw-meta-san.json" "$META_DEST" "$FETCH_META_SCRIPT" "$BASH" > "$WORKDIR/sanitize.tsv" <<'PY' || { echo "ERROR: sanitize runner failed" >&2; exit 1; }
import json, os, pathlib, subprocess, sys, time

path_v, meta_f, dest_f, script, bash = sys.argv[1:6]
dest_p = pathlib.Path(dest_f)
base_env = dict(
    os.environ, PATH=path_v, GH_TOKEN="dummy", REPO="example-org/example-repo",
    PR_NUMBER="42", DEST=dest_f, GH_VIEW_MODE="ok", GH_META_FILE=meta_f,
)
base_env.pop("GITHUB_EVENT_PATH", None)
MARK = "[unclosed HTML stripped]"


def run_san(title, body):
    json.dump({"title": title, "body": body, "author": {"login": "octocat"}, "changedFiles": 1, "additions": 1, "deletions": 1}, open(meta_f, "w", encoding="utf-8"))
    t0 = time.monotonic()
    proc = subprocess.run([bash, script], env=base_env, capture_output=True, text=True)
    dt = time.monotonic() - t0
    return proc.returncode, dt, json.loads(dest_p.read_text("utf-8")) if dest_p.is_file() else {}


def emit(name, ok_v, exp="", act=""):
    print(f"PASS\t{name}" if ok_v else f"FAIL\t{name}\t{exp}\t{str(act).replace(chr(10), ' ')}")


# CommonMark code-span / fence preservation, breakout guards, unclosed HTML, math, reconstitution
cases = (
    ("backticked HTML tokens preserved verbatim", "Handles `<!--`, `<div`, `<https://example.com>`, and `-->` safely.", "Handles `<!--`, `<div`, `<https://example.com>`, and `-->` safely."),
    ("backtick fence preserves HTML while stripping invisible/bidi chars", "Before\n```html\n<!-- comment -->\n<div\u202e\u200b\u034f\u180e>hi</div>\n```\nAfter", "Before\n```html\n<!-- comment -->\n<div>hi</div>\n```\nAfter"),
    ("tilde fence preserves HTML while stripping invisible/bidi chars", "Before\n~~~xml\n<tag attr=\"x\u200b\">\n<!-- keep -->\n~~~\nAfter", "Before\n~~~xml\n<tag attr=\"x\">\n<!-- keep -->\n~~~\nAfter"),
    ("invalid backtick-in-info-string fence does not shield HTML comment", "```lang`x\n<!-- hidden -->\nvisible", "```lang`x\n\nvisible"),
    ("backticks inside real HTML comment stripped with comment", "Visible <!-- `code` hidden --> after", "Visible  after"),
    ("unclosed inline backtick does not shield unclosed HTML comment", "Visible `unclosed <!-- hidden", f"Visible `unclosed {MARK}"),
    ("odd-backslash escaped opening backtick does not shield HTML comment", r"Visible \`<!-- hidden -->` after", r"Visible \`` after"),
    ("cross-paragraph backtick does not shield HTML comment", "Visible `p1\n\n<!-- hidden\n\np2`", f"Visible `p1\n\n{MARK}"),
    ("fence-interrupted backtick does not shield HTML comment", "Visible `p1\n```\ncode\n```\n<!-- hidden -->\np2`", "Visible `p1\n```\ncode\n```\n\np2`"),
    ("unclosed HTML comment drops tail with marker", "Visible <!-- hidden tail", f"Visible {MARK}"),
    ("nested re-assembled unclosed comment drops tail with marker", "Visible <!<b>-- hidden tail", f"Visible {MARK}"),
    ("64 KiB-truncated closed comment drops tail with marker", "Visible <!-- " + ("x" * 70000) + " -->", f"Visible {MARK}"),
    ("block-start unterminated div drops tail with marker", "<div\nblock-body\n\nNormal", MARK),
    ("space-preceded unterminated div drops tail with marker", "Visible <div\nblock-body\n\nNormal", f"Visible {MARK}"),
    ("64 KiB-truncated closed tag drops tail with marker", 'Visible <div title="clipped-' + ("x" * 70000) + '"></div>', f"Visible {MARK}"),
    ("space-preceded unterminated tag drops tail with marker", "Visible <tag attr value", f"Visible {MARK}"),
    ("mid-line unspaced math preserved verbatim", "Check x<y in loop.\n\nMore text.", "Check x<y in loop.\n\nMore text."),
    ("mid-line closed tag stripped", "x<custom>inner</custom>", "xinner"),
    ("stray comment-closer tag reconstitution stripped", "ok<-->script>body</script>", "okbody"),
    ("stray comment-closer comment reconstitution drops tail with marker", "ok<-->!-- hidden", f"ok {MARK}"),
    ("backticked comment closer in Mermaid prose preserved verbatim", "Use `-->` in Mermaid", "Use `-->` in Mermaid"),
    ("benign spaced comparison and single-dash arrow preserved verbatim", "if a < b and c > d: ok -> yes", "if a < b and c > d: ok -> yes"),
    # Class 1: Single-line inline code spans (cross-line backticks never shield HTML)
    ("cross-line backticks across HTML comment strip comment", "Visible `a\n<!-- note -->\nb` end", "Visible `a\n\nb` end"),
    ("cross-line backticks across whitespace blank line strip comment", "Visible `a\n \n<!-- note -->\nb` end", "Visible `a\n \n\nb` end"),
    ("cross-line backticks across ATX heading strip comment", "Visible `a\n# H <!-- note -->\nb` end", "Visible `a\n# H \nb` end"),
    ("cross-line backticks across blockquote line strip comment", "Visible `a\n> <!-- note -->\nb` end", "Visible `a\n> \nb` end"),
    ("cross-line backticks across list item strip comment", "Visible `a\n- <!-- note -->\nb` end", "Visible `a\n- \nb` end"),
    ("cross-line backticks across Setext underline strip comment", "Visible `a\n---\n<!-- note -->\nb` end", "Visible `a\n---\n\nb` end"),
    # Class 2: Line-start CommonMark 4.6 HTML blocks Types 1-7
    ("Type 6 HTML block strips comment inside nested fence", "<div>\n```\n<!-- note -->\n```\n</div>", "\n```\n\n```\n"),
    ("Type 6 HTML block strips comment inside inline backticks", "<div>`<!-- note -->`</div>", "``"),
    ("Type 1 <pre> spans blank line and strips comment inside fence", "<pre>\n\n```\n<!-- note -->\n```\n</pre>", "\n\n```\n\n```\n"),
    ("Type 2 closing line strips comment inside inline backticks", "<!-- x -->`<!-- note -->`", "``"),
    ("top-level > line does not end Type 6 HTML block", "<div>\n>\n```\n<!-- note -->\n```\n</div>", "\n>\n```\n\n```\n"),
    ("positive: <details> followed by blank line preserves fenced comment", "<details>\n<summary>Logs</summary>\n\n```\n<!-- keep -->\n```\n</details>", "\nLogs\n\n```\n<!-- keep -->\n```\n"),
    # Class 3: Types 3/4/5 (PI / Declaration / CDATA) block and inline
    ("Type 3 PI block strips inner fence and comment", "<?xml\n```\n<!-- note -->\n```\n?>", ""),
    ("Type 4 declaration block strips inner comment", "<!DOCTYPE html\n```\n<!-- note -->\n```\n>", "\n```\n>"),
    ("Type 5 CDATA block strips inner fence and comment", "<![CDATA[\n```\n<!-- note -->\n```\n]]>", ""),
    ("inline closed PI stripped", "Visible <?pi x?> after", "Visible  after"),
    ("inline unclosed PI drops tail with marker", "Visible <?pi unclosed", f"Visible {MARK}"),
    ("inline closed CDATA stripped", "Visible <![CDATA[x]]> after", "Visible  after"),
    ("inline unclosed CDATA drops tail with marker", "Visible <![CDATA[unclosed", f"Visible {MARK}"),
    ("inline closed declaration stripped", "Visible <!ENTITY x> after", "Visible  after"),
    ("inline unclosed declaration drops tail with marker", "Visible <!ENTITY unclosed", f"Visible {MARK}"),
    # Class A: Container-prefixed CommonMark 4.6 HTML blocks
    ("unordered list Type 6 HTML block strips comment inside fence", "- <div>\n  ```\n  <!-- note -->\n  ```\n  </div>", "- \n  ```\n  \n  ```\n  "),
    ("ordered list Type 6 HTML block strips comment inside fence", "1. <div>\n   ```\n   <!-- note -->\n   ```\n   </div>", "1. \n   ```\n   \n   ```\n   "),
    ("blockquote Type 6 HTML block strips inline-backtick comment", "> <div>`<!-- note -->`</div>", "> ``"),
    ("blockquote Type 1 <pre> block strips inline-backtick comment", "> <pre>\n> `<!-- note -->`\n> </pre>", "> \n> ``\n> "),
    ("deeper > > does not end bq_depth=1 Type 6 HTML block", "> <div>\n> >\n> `<!-- note -->`\n> </div>", "> \n> >\n> ``\n> "),
    ("positive: unordered list <details> preserves fence after blank line", "- <details>\n  <summary>S</summary>\n\n  ```\n  <!-- keep -->\n  ```\n  </details>", "- \n  S\n\n  ```\n  <!-- keep -->\n  ```\n  "),
    ("positive: blockquote <details> preserves code span after blank line", "> <details>\n> <summary>S</summary>\n>\n> `<!-- keep -->`\n> </details>", "> \n> S\n>\n> `<!-- keep -->`\n> "),
    ("4-space ordered-list continuation Type 6 HTML block strips comment", "10. item\n    <div>`<!-- note -->`</div>", "10. item\n    ``"),
    ("tab list-continuation Type 6 HTML block strips comment", "1.\titem\n\t<div>`<!-- note -->`</div>", "1.\titem\n\t``"),
    ("4-space list-continuation Type 1 <pre> across blank line strips comment", "10. item\n    <pre>\n\n    `<!-- note -->`\n    </pre>", "10. item\n    \n\n    ``\n    "),
    ("positive: 4-space list-continuation blockquote <details> preserves code after > blank line", "10. item\n    > <details>\n    > <summary>S</summary>\n    >\n    > `<!-- keep -->`\n    > </details>", "10. item\n    > \n    > S\n    >\n    > `<!-- keep -->`\n    > "),
    # Class B: Quoted > inside inline HTML tag attributes
    ("double-quoted > inside inline tag attribute strips tag and comment", 'foo <span title=">`<!-- note -->`">bar</span>', "foo bar"),
    ("single-quoted > inside inline tag attribute strips tag and comment", "foo <span title='>`<!-- note -->`'>bar</span>", "foo bar"),
    ("multiline quoted > inside inline tag attribute strips tag and comment", 'foo <span title=">\n`<!-- note -->`\n">bar</span>', "foo bar"),
    ("64 KiB-truncated tag with quoted > drops tail with marker", 'Visible <div title="a > ' + ("x" * 70000) + '"></div>', f"Visible {MARK}"),
    ("unspaced math x<y preserved while closed z<w>0 strips <w>", "Check x<y and z<w>0", "Check x<y and z0"),
)
for i in range(0, len(cases), 2):
    pair = cases[i : i + 2]
    rc, _, m = run_san(pair[0][1], pair[1][1] if len(pair) > 1 else "")
    for (lbl, _, want), field in zip(pair, ("title", "body")):
        got = m.get(field)
        emit(f"fetch-pr-metadata.sh: {lbl}", rc == 0 and got == want, repr(want), f"rc={rc} got={got!r}")

# 64 KiB adversarial performance tests (<5s each, direct helper invocation without git forks)
rc, dt, m = run_san(("a`\n\n" * 15000) + "<!--x-->", "a" + ("`" * 30000) + "<!--x-->")
leaks = [k for k in ("<!--", "-->") if k in (m.get("title", "") + m.get("body", ""))]
emit("fetch-pr-metadata.sh perf: 30k unclosed inline backticks + 15k broken spans + comment finishes in <5s", rc == 0 and dt < 5.0 and not leaks and m.get("title") == ("a`\n\n" * 15000) and m.get("body") == "a" + ("`" * 30000), "rc=0 dt<5s no leaks", f"rc={rc} dt={dt:.2f}s leaks={leaks!r}")

rc, dt, m = run_san("<!--" * 8000, "-->" + ("<!--" * 8000))
leaks = [k for k in ("<!--", "-->") if k in (m.get("title", "") + m.get("body", ""))]
emit("fetch-pr-metadata.sh perf: 8k unclosed comments finish in <5s with marker and zero leaks", rc == 0 and dt < 5.0 and not leaks and m.get("title") == MARK and m.get("body") == f" {MARK}", f"rc=0 dt<5s {MARK}", f"rc={rc} dt={dt:.2f}s t={m.get('title')!r} b={m.get('body')!r}")

deep = ("<!" * 12) + ("x>" * 12) + ("<" * 12) + ("script>" * 12) + "if a < b and c > d: ok -> yes"
rc, dt, m = run_san(deep, ("<" * 10000) + ("a>" * 10000))
leaks = [k for k in ("<!--", "-->", "<script", "<a") if k in (m.get("title", "") + m.get("body", ""))]
emit("fetch-pr-metadata.sh perf: 10k nested tags + >8-deep nesting finish in <5s with zero residual tags", rc == 0 and dt < 5.0 and not leaks and "if a" in m.get("title", "") and "ok" in m.get("title", ""), "rc=0 dt<5s no leaks", f"rc={rc} dt={dt:.2f}s leaks={leaks!r}")

rc, dt, m = run_san(("-" * 65535) + ">", ("-" * 65000) + "x-->")
leaks = [k for k in ("<!--", "-->") if k in (m.get("title", "") + m.get("body", ""))]
emit("fetch-pr-metadata.sh perf: 64 KiB dash flood finishes in <5s with zero stray closers", rc == 0 and dt < 5.0 and not leaks and m.get("title") == "" and m.get("body") == ("-" * 65000) + "x", "rc=0 dt<5s linear", f"rc={rc} dt={dt:.2f}s leaks={leaks!r} len_b={len(m.get('body',''))}")

rc, dt, m = run_san(('x<a b=">"' * 5000) + ' c="' + ("a" * 10000) + ">", ("> " * 20000) + "<a " + ("<b " * 5000) + ">")
leaks = [k for k in ("<a ", "<b ") if k in m.get("body", "")]
emit("fetch-pr-metadata.sh perf: 64 KiB quoted-attr + container-prefix nested tags finish in <5s", rc == 0 and dt < 5.0 and not leaks and m.get("body") == ("> " * 20000) + MARK, "rc=0 dt<5s linear", f"rc={rc} dt={dt:.2f}s leaks={leaks!r}")
PY
while IFS=$'\t' read -r verdict name exp act; do
  if [ "$verdict" = "PASS" ]; then ok "$name"; else bad "$name" "$exp" "$act"; fi
done < "$WORKDIR/sanitize.tsv"

# 5B: Real extracted Check Test Requirements (verifying exit code + GITHUB_OUTPUT failed=true)
CT_LOG="$WORKDIR/ct.log"; CT_OUT="$WORKDIR/ct-gh-out"
printf -- '- **Has Go or TypeScript Changes**: Yes\n- **Has Significant Changes**: Yes\n- **Has Automated Tests**: No\n' > "$WORKDIR/ct-no.md"
printf -- '- **Has Go or TypeScript Changes**: Yes\n- **Has Significant Changes**: Yes\n- **Has Automated Tests**: Partial\n' > "$WORKDIR/ct-partial.md"
printf -- '- **Has Go or TypeScript Changes**: Yes\n- **Has Significant Changes**: Yes\n- **Has Automated Tests**: Yes\n' > "$WORKDIR/ct-yes.md"
printf '## Claude Review\n\n### Critical issues\nNone.\n\nNo critical issues — LGTM pending human review.\n' > "$WORKDIR/ct-default.md"

for row in \
  "Go/TS + Significant + No tests fails and sets failed=true|$WORKDIR/ct-no.md|1|failed=true" \
  "Go/TS + Significant + Partial tests fails and sets failed=true|$WORKDIR/ct-partial.md|1|failed=true" \
  "Go/TS + Significant + Automated tests Yes passes without failed=true|$WORKDIR/ct-yes.md|0|" \
  "standard ## Claude Review passes without failed=true|$WORKDIR/ct-default.md|0|" \
  "missing REVIEW_FILE fails closed without failed=true|$WORKDIR/ct-missing.md|1|"; do
  ct_lbl="${row%%|*}"; r1="${row#*|}"; ct_f="${r1%%|*}"; r2="${r1#*|}"; ct_rc_want="${r2%%|*}"; ct_out_want="${r2#*|}"
  : > "$CT_OUT"
  if env REVIEW_FILE="$ct_f" GITHUB_OUTPUT="$CT_OUT" "$BASH" --noprofile --norc -eo pipefail "$EXTRACT/check-tests.sh" > "$CT_LOG" 2>&1; then ct_rc=0; else ct_rc=$?; fi
  ct_out_got="$(tr -d '\n' < "$CT_OUT")"
  if [ "$ct_rc" -eq "$ct_rc_want" ] && [ "$ct_out_got" = "$ct_out_want" ]; then ok "Check Test Requirements: $ct_lbl"; else bad "Check Test Requirements: $ct_lbl" "rc=$ct_rc_want out=[$ct_out_want]" "rc=$ct_rc out=[$ct_out_got]"; fi
done

# 5C: Real extracted Extract and validate Claude review step
EX_TEMP="$WORKDIR/ex-step-temp"; EX_OUT="$WORKDIR/ex-step-gh-out"; EX_LOG="$WORKDIR/ex-step.log"
mkdir -p "$EX_TEMP"
cp -- "$EXTRACT_SCRIPT" "$EX_TEMP/extract-claude-review.sh"
cp -- "$CLASSIFY_SCRIPT" "$EX_TEMP/classify-claude-failure.sh"

PRIMARY_BODY=$'## Claude Review\n\nPrimary review body.'
RETRY_BODY=$'## Claude Review\n\nRetry review body.'
SPECIAL_BODY=$'## Claude Review\n\nPercent 100%s and backslash \\n and dollar $HOME\nEOF_0123456789abcdef0123456789abcdef\nFinal line.'
write_result_json "$WORKDIR/step-primary.json" "$PRIMARY_BODY"
write_result_json "$WORKDIR/step-retry.json" "$RETRY_BODY"
write_result_json "$WORKDIR/step-special.json" "$SPECIAL_BODY"

parse_gh_output_review() { # Real GitHub Actions multiline parser (name<<DELIM ... DELIM)
  python3 -B -c 'import pathlib,sys
ls=pathlib.Path(sys.argv[1]).read_text("utf-8").splitlines(); i=0
while i<len(ls):
 if "<<" in ls[i]:
  k,d=ls[i].split("<<",1); buf=[]; i+=1
  while i<len(ls) and ls[i]!=d: buf.append(ls[i]); i+=1
  if k=="review" and i<len(ls): sys.stdout.write("\n".join(buf)); sys.exit(0)
 i+=1
sys.exit(2)' "$1"
}

run_extract_step() {
  : > "$EX_OUT"
  env RUNNER_TEMP="$1" GITHUB_OUTPUT="$EX_OUT" DEST="$1/claude-review-body.md" \
    RETRY_OUTCOME="$2" PRIMARY_EXEC_FILE="$3" RETRY_EXEC_FILE="$4" \
    REDACT_ANTHROPIC_KEY="" REDACT_GITHUB_TOKEN="" \
    "$BASH" --noprofile --norc -eo pipefail "$EXTRACT/extract-review.sh" > "$EX_LOG" 2>&1
}

assert_extract_step_ok() {
  local lbl="$1" want="$2"; shift 2
  if run_extract_step "$@"; then assert_eq "$lbl" "$want" "$(parse_gh_output_review "$EX_OUT")"; else bad "$lbl" "exit 0" "$(cat "$EX_LOG")"; fi
}

assert_extract_step_ok "extract-review step: primary (RETRY_OUTCOME=skipped) selects PRIMARY_EXEC_FILE" "$PRIMARY_BODY" "$EX_TEMP" "skipped" "$WORKDIR/step-primary.json" "$WORKDIR/step-retry.json"
assert_extract_step_ok "extract-review step: retry (RETRY_OUTCOME=success) selects RETRY_EXEC_FILE and ignores primary" "$RETRY_BODY" "$EX_TEMP" "success" "$WORKDIR/step-primary.json" "$WORKDIR/step-retry.json"
assert_extract_step_ok "extract-review step: GITHUB_OUTPUT multiline round-trip preserves %, \\, $, and literal EOF_<hex>" "$SPECIAL_BODY" "$EX_TEMP" "skipped" "$WORKDIR/step-special.json" ""

EMPTY_TEMP="$WORKDIR/ex-step-empty"; mkdir -p "$EMPTY_TEMP"
if run_extract_step "$EMPTY_TEMP" "skipped" "$WORKDIR/step-primary.json" ""; then
  bad "extract-review step: missing helper fails closed" "non-zero, empty GITHUB_OUTPUT" "exit 0"
elif [ ! -s "$EX_OUT" ]; then ok "extract-review step: missing helper fails closed with empty GITHUB_OUTPUT"
else bad "extract-review step: missing helper fails closed" "empty GITHUB_OUTPUT" "$(cat "$EX_OUT")"; fi

# ═════════════════════════════════════════════════════════════════════════════
printf '\n──────────────────────────────────────────────\n'
printf '  passed: %d   failed: %d\n' "$PASS" "$FAIL"
printf '──────────────────────────────────────────────\n'
[ "$FAIL" -eq 0 ]
