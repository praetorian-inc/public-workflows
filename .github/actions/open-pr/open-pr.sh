#!/usr/bin/env bash
# First-party composite action implementation for .github/actions/open-pr.
#
# Stages working-tree changes into an isolated temporary index, creates a
# commit via git plumbing without mutating HEAD, local branches, or .git/index,
# pushes to origin using ephemeral memory-only Git auth (compatible with
# actions/checkout persist-credentials: false), and idempotently opens,
# updates, or closes a pull request on github.com via gh.
#
# Fail-closed: all inputs and target repository identity are validated before
# any git or gh mutation.
# Compatible with both Bash 3.2 (macOS) and Bash 5+ (Ubuntu runners).
set -euo pipefail

# Isolate the auth token immediately in a non-exported shell variable so local
# git operations, python3, and subprocesses never inherit ambient credentials.
AUTH_TOKEN="${INPUT_TOKEN-}"
unset INPUT_TOKEN GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN

# Defaults apply only when a variable is unset (direct CLI/test invocations);
# explicitly empty strings are preserved so fail-closed validation catches them.
INPUT_BRANCH="${INPUT_BRANCH-}"
INPUT_BRANCH_SUFFIX="${INPUT_BRANCH_SUFFIX-}"
INPUT_BASE="${INPUT_BASE-main}"
INPUT_ADD_PATHS="${INPUT_ADD_PATHS-}"
INPUT_COMMIT_MESSAGE="${INPUT_COMMIT_MESSAGE-}"
INPUT_TITLE="${INPUT_TITLE-}"
INPUT_BODY="${INPUT_BODY-}"
INPUT_BODY_FILE="${INPUT_BODY_FILE-}"
INPUT_LABELS="${INPUT_LABELS-}"
INPUT_DRAFT="${INPUT_DRAFT-false}"
INPUT_DELETE_BRANCH="${INPUT_DELETE_BRANCH-false}"
INPUT_AUTHOR_NAME="${INPUT_AUTHOR_NAME-github-actions[bot]}"
INPUT_AUTHOR_EMAIL="${INPUT_AUTHOR_EMAIL-41898282+github-actions[bot]@users.noreply.github.com}"

die() {
  printf 'open-pr: error: %s\n' "$1" >&2
  exit 1
}

has_line_break() {
  case "$1" in
    *$'\n'*|*$'\r'*) return 0 ;;
    *) return 1 ;;
  esac
}

to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

trim_spaces() {
  local s="$1"
  s="${s#"${s%%[! ]*}"}"
  s="${s%"${s##*[! ]}"}"
  printf '%s' "$s"
}

trim_whitespace() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Safe wrappers: disable repo-controlled hooks/fsmonitor on every git call and
# scope GH_TOKEN strictly to network git calls and gh invocations.
git_safe() {
  git \
    -c core.hooksPath=/dev/null \
    -c core.fsmonitor=false \
    "$@"
}

git_net() {
  GH_TOKEN="$AUTH_TOKEN" \
  GH_PROMPT_DISABLED=1 \
  GH_NO_UPDATE_NOTIFIER=1 \
  GIT_TERMINAL_PROMPT=0 \
  git_safe \
    -c 'http.https://github.com/.extraheader=' \
    -c 'credential.helper=' \
    -c 'credential.helper=!gh auth git-credential' \
    "$@"
}

gh_cmd() {
  GH_TOKEN="$AUTH_TOKEN" \
  GH_REPO="$REPO_SLUG" \
  GH_PROMPT_DISABLED=1 \
  GH_NO_UPDATE_NOTIFIER=1 \
  GIT_TERMINAL_PROMPT=0 \
  gh "$@"
}

validate_single_line_nonempty() {
  local field="$1"
  local val="$2"
  [[ -n "${val//[[:space:]]/}" ]] || die "${field} must not be empty"
  if has_line_break "$val"; then
    die "${field} must be a single line"
  fi
}

validate_branch_name() {
  local field="$1"
  local val="$2"
  [[ -n "$val" ]] || die "${field} must not be empty"
  if has_line_break "$val"; then
    die "${field} must be a single line"
  fi
  case "$val" in
    -*) die "${field} must not start with '-'" ;;
    refs/*) die "${field} must not start with 'refs/'" ;;
  esac
  if ! git_safe check-ref-format "refs/heads/${val}" >/dev/null 2>&1; then
    die "${field} is not a valid git branch name: ${val}"
  fi
}

validate_bool() {
  local field="$1"
  local val="$2"
  case "$val" in
    true|false) return 0 ;;
    *) die "${field} must be 'true' or 'false'" ;;
  esac
}

validate_repo_segment() {
  local seg="$1"
  [[ -n "$seg" && "$seg" != "." && "$seg" != ".." ]] || return 1
  case "$seg" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

validate_owner_repo_slug() {
  local raw="$1"
  local source="$2"
  local owner=""
  local repo=""
  VALIDATED_SLUG=""
  case "$raw" in
    */*/*) die "invalid owner/repo from ${source}" ;;
    */*)
      owner="${raw%%/*}"
      repo="${raw#*/}"
      ;;
    *)
      die "invalid owner/repo from ${source}"
      ;;
  esac
  if ! validate_repo_segment "$owner" || ! validate_repo_segment "$repo"; then
    die "invalid owner/repo from ${source}"
  fi
  VALIDATED_SLUG="${owner}/${repo}"
}

validate_host_env() {
  local lower_val=""
  if [[ -n "${GH_HOST:-}" ]]; then
    if has_line_break "$GH_HOST"; then
      die "GH_HOST must be a single line"
    fi
    lower_val="$(to_lower "$GH_HOST")" || die "failed to normalize GH_HOST"
    if [[ "$lower_val" != "github.com" ]]; then
      die "unsupported GH_HOST '${GH_HOST}'; only github.com is supported"
    fi
    unset GH_HOST
  fi

  if [[ -n "${GITHUB_SERVER_URL:-}" ]]; then
    if has_line_break "$GITHUB_SERVER_URL"; then
      die "GITHUB_SERVER_URL must be a single line"
    fi
    lower_val="$(to_lower "${GITHUB_SERVER_URL%/}")" || die "failed to normalize GITHUB_SERVER_URL"
    if [[ "$lower_val" != "https://github.com" ]]; then
      die "unsupported GITHUB_SERVER_URL '${GITHUB_SERVER_URL}'; only https://github.com is supported"
    fi
  fi
}

parse_gh_repo_slug() {
  local gh_repo_val="$1"
  PARSED_GH_REPO_SLUG=""
  if has_line_break "$gh_repo_val"; then
    die "GH_REPO must be a single line"
  fi
  case "$gh_repo_val" in
    */*/*/*)
      die "GH_REPO must be OWNER/REPO or github.com/OWNER/REPO"
      ;;
    */*/*)
      local gh_host="${gh_repo_val%%/*}"
      local gh_rest="${gh_repo_val#*/}"
      local gh_host_lower=""
      gh_host_lower="$(to_lower "$gh_host")" || die "failed to normalize GH_REPO host"
      if [[ "$gh_host_lower" != "github.com" ]]; then
        die "unsupported non-github.com host in GH_REPO: ${gh_host}"
      fi
      validate_owner_repo_slug "$gh_rest" "GH_REPO"
      PARSED_GH_REPO_SLUG="$VALIDATED_SLUG"
      ;;
    */*)
      validate_owner_repo_slug "$gh_repo_val" "GH_REPO"
      PARSED_GH_REPO_SLUG="$VALIDATED_SLUG"
      ;;
    *)
      die "GH_REPO must be OWNER/REPO or github.com/OWNER/REPO"
      ;;
  esac
}

# Sets PARSED_ORIGIN_SLUG to owner/repo for remote github.com URLs, empty for
# local file:// or filesystem paths, and fails closed on non-github.com hosts,
# RFC 3986 authority tricks (?/#/\), whitespace/control chars, or bad schemes.
parse_github_origin_url() {
  local url="$1"
  PARSED_ORIGIN_SLUG=""
  if [[ -z "$url" ]]; then
    return 0
  fi
  PARSED_ORIGIN_SLUG="$(python3 -I - "$url" <<'PY'
import re
import sys
from urllib.parse import urlsplit

SEG_RE = re.compile(r"^[A-Za-z0-9._-]+$")
FORBIDDEN_RE = re.compile(r"[\x00-\x20\x7f\\?#]")

url = sys.argv[1]
if "\n" in url or "\r" in url:
    raise SystemExit("origin remote URL must be a single line")
if FORBIDDEN_RE.search(url):
    raise SystemExit("origin remote URL contains forbidden characters")


def parse_owner_repo_path(path):
    cleaned = path
    if cleaned.startswith("/"):
        cleaned = cleaned[1:]
    if cleaned.endswith("/"):
        cleaned = cleaned[:-1]
    if cleaned.endswith(".git"):
        cleaned = cleaned[:-4]
    parts = cleaned.split("/")
    if len(parts) != 2:
        raise SystemExit("invalid owner/repo from origin remote URL")
    owner, repo = parts
    for seg in (owner, repo):
        if not seg or seg in (".", "..") or not SEG_RE.match(seg):
            raise SystemExit("invalid owner/repo from origin remote URL")
    return f"{owner}/{repo}"


if "://" in url:
    parsed = urlsplit(url)
    scheme = parsed.scheme.lower()
    if scheme == "file":
        sys.exit(0)
    if scheme not in ("https", "ssh"):
        raise SystemExit("unsupported origin URL scheme; use https://github.com/...")
    if parsed.query or parsed.fragment:
        raise SystemExit("origin remote URL must not contain query or fragment")
    try:
        _ = parsed.port
    except ValueError:
        raise SystemExit("invalid port in origin remote URL")
    netloc = parsed.netloc
    if netloc.count("@") > 1:
        raise SystemExit("invalid authority in origin remote URL")
    if "@" in netloc and not netloc.split("@", 1)[0]:
        raise SystemExit("empty userinfo in origin remote URL")
    hostport = netloc.rsplit("@", 1)[-1]
    if ":" in hostport:
        port_str = hostport.rsplit(":", 1)[-1]
        if not port_str or not port_str.isdigit():
            raise SystemExit("invalid port in origin remote URL")
    hostname = (parsed.hostname or "").lower()
    if hostname != "github.com":
        raise SystemExit(f"unsupported non-github.com origin host: {parsed.hostname or ''}")
    if not parsed.path or not parsed.path.startswith("/"):
        raise SystemExit("invalid origin remote URL: missing repository path")
    print(parse_owner_repo_path(parsed.path))
    sys.exit(0)

if ":" in url:
    left, right = url.split(":", 1)
    if "/" not in left:
        host = left
        if "@" in left:
            if left.count("@") != 1:
                raise SystemExit("invalid SCP-style origin remote URL")
            user, host = left.split("@", 1)
            if not user:
                raise SystemExit("invalid SCP-style origin remote URL")
        if host.lower() != "github.com":
            raise SystemExit(f"unsupported non-github.com origin host: {host}")
        print(parse_owner_repo_path(right))
        sys.exit(0)

sys.exit(0)
PY
  )" || exit 1
}

# Deterministically resolve github.com target repository (owner/repo):
# validate both origin fetch and push URLs first, enforce consistency with
# GH_REPO if set, and fall back to GITHUB_REPOSITORY only for local origins.
resolve_repo_target() {
  validate_host_env

  local fetch_url=""
  local push_url=""
  local origin_fetch_slug=""
  local origin_push_slug=""
  local origin_slug=""
  local fetch_lower=""
  local push_lower=""

  fetch_url="$(git_safe remote get-url --all origin 2>/dev/null || true)"
  push_url="$(git_safe remote get-url --push --all origin 2>/dev/null || true)"
  parse_github_origin_url "$fetch_url"
  origin_fetch_slug="$PARSED_ORIGIN_SLUG"
  parse_github_origin_url "$push_url"
  origin_push_slug="$PARSED_ORIGIN_SLUG"

  if [[ -n "$origin_fetch_slug" || -n "$origin_push_slug" ]]; then
    if [[ -z "$origin_fetch_slug" || -z "$origin_push_slug" ]]; then
      die "origin fetch and push URLs disagree"
    fi
    fetch_lower="$(to_lower "$origin_fetch_slug")" || die "failed to normalize fetch slug"
    push_lower="$(to_lower "$origin_push_slug")" || die "failed to normalize push slug"
    if [[ "$fetch_lower" != "$push_lower" ]]; then
      die "origin fetch and push URLs disagree (${origin_fetch_slug} vs ${origin_push_slug})"
    fi
    origin_slug="$origin_fetch_slug"
  fi

  local gh_repo_val="${GH_REPO:-}"
  unset GH_REPO
  if [[ -n "$gh_repo_val" ]]; then
    local gh_repo_slug=""
    local gh_lower=""
    local origin_lower=""
    parse_gh_repo_slug "$gh_repo_val"
    gh_repo_slug="$PARSED_GH_REPO_SLUG"
    if [[ -n "$origin_slug" ]]; then
      gh_lower="$(to_lower "$gh_repo_slug")" || die "failed to normalize GH_REPO"
      origin_lower="$(to_lower "$origin_slug")" || die "failed to normalize origin slug"
      if [[ "$gh_lower" != "$origin_lower" ]]; then
        die "GH_REPO (${gh_repo_slug}) does not match origin repository (${origin_slug})"
      fi
    fi
    REPO_SLUG="$gh_repo_slug"
    REPO_OWNER="${gh_repo_slug%%/*}"
    return 0
  fi

  if [[ -n "$origin_slug" ]]; then
    REPO_SLUG="$origin_slug"
    REPO_OWNER="${origin_slug%%/*}"
    return 0
  fi

  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    if has_line_break "$GITHUB_REPOSITORY"; then
      die "GITHUB_REPOSITORY must be a single line"
    fi
    validate_owner_repo_slug "$GITHUB_REPOSITORY" "GITHUB_REPOSITORY"
    REPO_SLUG="$VALIDATED_SLUG"
    REPO_OWNER="${REPO_SLUG%%/*}"
    return 0
  fi

  die "could not resolve target repository from GH_REPO, origin remote, or GITHUB_REPOSITORY"
}

# Sets RESOLVED_REMOTE_OID to the exact ref OID on origin (or empty if absent).
# Avoids command substitution around the function so Bash 3.2 preserves set -e.
resolve_remote_head_oid() {
  local ref="$1"
  local remote_raw=""
  local oid=""
  RESOLVED_REMOTE_OID=""
  remote_raw="$(git_net ls-remote --heads origin "refs/heads/${ref}")" \
    || die "git ls-remote failed for refs/heads/${ref}"
  if [[ -n "$remote_raw" ]]; then
    oid="$(printf '%s\n' "$remote_raw" | REF="refs/heads/${ref}" awk '$2 == ENVIRON["REF"] { print $1 }')" \
      || die "failed to parse ls-remote output for refs/heads/${ref}"
  fi
  if [[ -z "$oid" ]]; then
    return 0
  fi
  if has_line_break "$oid"; then
    die "unexpected multiple ls-remote matches for refs/heads/${ref}"
  fi
  case "$oid" in
    ''|*[!0-9a-fA-F]*) die "unexpected ls-remote OID for refs/heads/${ref}" ;;
  esac
  if (( ${#oid} != 40 && ${#oid} != 64 )); then
    die "unexpected ls-remote OID length for refs/heads/${ref}"
  fi
  RESOLVED_REMOTE_OID="$oid"
}

emit_output_kv() {
  local key="$1"
  local val="$2"
  if has_line_break "$val"; then
    die "refusing to write multiline value to GITHUB_OUTPUT key '${key}'"
  fi
  printf '%s=%s\n' "$key" "$val" >> "$GITHUB_OUTPUT"
}

emit_outputs() {
  local op="$1"
  local pr_num="${2:-}"
  local pr_url="${3:-}"
  local branch="$4"

  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    emit_output_kv "pull-request-number" "$pr_num"
    emit_output_kv "pull-request-url" "$pr_url"
    emit_output_kv "pull-request-operation" "$op"
    emit_output_kv "branch" "$branch"
  fi
}

# Query open same-repo PR via REST pulls endpoint using server-side
# head="${REPO_OWNER}:${BRANCH}" filtering so fork PRs cannot crowd out results.
find_open_pr() {
  local raw_json=""
  local parsed=""
  OPEN_PR_NUM=""
  OPEN_PR_URL=""
  OPEN_PR_HEAD_SHA=""
  rm -f -- "$TMPDIR_RUN/open-pr.json"

  raw_json="$(gh_cmd api --method GET "repos/${REPO_SLUG}/pulls" \
    -f state=open \
    -f base="$BASE" \
    -f head="${REPO_OWNER}:${BRANCH}" \
    -f per_page=100)" \
    || die "failed to query open pull requests for ${REPO_SLUG}"

  printf '%s\n' "$raw_json" > "$TMPDIR_RUN/pulls-raw.json"
  parsed="$(python3 -I - "$TMPDIR_RUN/pulls-raw.json" "$TMPDIR_RUN/open-pr.json" "$REPO_SLUG" "$BASE" "$BRANCH" <<'PY'
import json
import sys

raw_path, out_path, repo_slug, base_branch, head_branch = sys.argv[1:6]

with open(raw_path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

if not isinstance(data, list):
    raise SystemExit("expected JSON array from pulls API")

matched = None
for pr in data:
    if not isinstance(pr, dict):
        raise SystemExit("expected JSON object entry in pulls API response")
    if pr.get("state") != "open":
        continue
    head = pr.get("head")
    base = pr.get("base")
    if not isinstance(head, dict) or not isinstance(base, dict):
        continue
    head_repo = head.get("repo")
    base_repo = base.get("repo")
    if not isinstance(head_repo, dict) or not isinstance(base_repo, dict):
        continue
    head_full = head_repo.get("full_name")
    base_full = base_repo.get("full_name")
    if not isinstance(head_full, str) or not isinstance(base_full, str):
        continue
    if head_full.casefold() != base_full.casefold():
        continue
    if head_full.casefold() != repo_slug.casefold():
        continue
    if head.get("ref") != head_branch or base.get("ref") != base_branch:
        continue
    matched = pr
    break

if matched is None:
    sys.exit(0)

num = matched.get("number")
html_url = matched.get("html_url")
head_sha = matched.get("head", {}).get("sha")
if not isinstance(num, int) or isinstance(num, bool) or num <= 0:
    raise SystemExit("missing or invalid PR number in pulls API response")
if (
    not isinstance(html_url, str)
    or not html_url
    or "\n" in html_url
    or "\r" in html_url
    or not (html_url.startswith("http://") or html_url.startswith("https://"))
):
    raise SystemExit("missing or invalid PR html_url in pulls API response")
if (
    not isinstance(head_sha, str)
    or len(head_sha) not in (40, 64)
    or any(ch not in "0123456789abcdefABCDEF" for ch in head_sha)
):
    raise SystemExit("missing or invalid head.sha in pulls API response")
head_sha = head_sha.lower()

title = matched.get("title")
if title is not None and not isinstance(title, str):
    raise SystemExit("invalid PR title in pulls API response")
body = matched.get("body")
if body is not None and not isinstance(body, str):
    raise SystemExit("invalid PR body in pulls API response")

raw_labels = matched.get("labels")
if raw_labels is None:
    raw_labels = []
if not isinstance(raw_labels, list):
    raise SystemExit("invalid PR labels in pulls API response")
norm_labels = []
for item in raw_labels:
    if not isinstance(item, dict) or not isinstance(item.get("name"), str):
        raise SystemExit("invalid label entry in pulls API response")
    norm_labels.append({"name": item["name"]})

normalized = {
    "number": num,
    "html_url": html_url,
    "head_sha": head_sha,
    "title": "" if title is None else title,
    "body": "" if body is None else body,
    "labels": norm_labels,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(normalized, fh)

print(num)
print(html_url)
print(head_sha)
PY
  )" || exit 1

  if [[ -n "$parsed" ]]; then
    local rest=""
    OPEN_PR_NUM="${parsed%%$'\n'*}"
    rest="${parsed#*$'\n'}"
    OPEN_PR_URL="${rest%%$'\n'*}"
    OPEN_PR_HEAD_SHA="${rest#*$'\n'}"
    case "$OPEN_PR_NUM" in
      ''|*[!0-9]*) die "invalid PR number from pulls API: ${OPEN_PR_NUM}" ;;
    esac
    case "$OPEN_PR_URL" in
      http://*|https://*) ;;
      *) die "invalid PR url from pulls API: ${OPEN_PR_URL}" ;;
    esac
    case "$OPEN_PR_HEAD_SHA" in
      ''|*[!0-9a-fA-F]*) die "invalid head.sha from pulls API: ${OPEN_PR_HEAD_SHA}" ;;
    esac
    if (( ${#OPEN_PR_HEAD_SHA} != 40 && ${#OPEN_PR_HEAD_SHA} != 64 )); then
      die "invalid head.sha length from pulls API: ${OPEN_PR_HEAD_SHA}"
    fi
  fi
}

apply_labels() {
  local pr_num="$1"
  if (( ${#LABELS[@]} == 0 )); then
    return 0
  fi
  python3 -I - "$TMPDIR_RUN/labels.json" "${LABELS[@]}" <<'PY'
import json
import sys

out_path = sys.argv[1]
labels = list(dict.fromkeys(sys.argv[2:]))
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump({"labels": labels}, fh)
PY
  gh_cmd api --method POST "repos/${REPO_SLUG}/issues/${pr_num}/labels" --input "$TMPDIR_RUN/labels.json" >/dev/null
}

# ---------------------------------------------------------------------------
# Phase 1: Fail-closed input validation (before any git or gh mutation)
# ---------------------------------------------------------------------------

[[ -n "$AUTH_TOKEN" ]] || die "token must not be empty"
if has_line_break "$AUTH_TOKEN"; then
  die "token must be a single line"
fi

validate_branch_name "base" "$INPUT_BASE"
BASE="$INPUT_BASE"

validate_branch_name "branch" "$INPUT_BRANCH"
case "$INPUT_BRANCH_SUFFIX" in
  "")
    BRANCH="$INPUT_BRANCH"
    ;;
  timestamp)
    BRANCH="${INPUT_BRANCH}-$(date -u +%s)"
    validate_branch_name "branch" "$BRANCH"
    ;;
  *)
    die "branch-suffix must be '' or 'timestamp'"
    ;;
esac

if [[ "$BRANCH" == "$BASE" ]]; then
  die "branch must not equal base (${BASE})"
fi

validate_bool "draft" "$INPUT_DRAFT"
validate_bool "delete-branch" "$INPUT_DELETE_BRANCH"

[[ -n "${INPUT_COMMIT_MESSAGE//[[:space:]]/}" ]] || die "commit-message must not be empty"
validate_single_line_nonempty "title" "$INPUT_TITLE"
validate_single_line_nonempty "author-name" "$INPUT_AUTHOR_NAME"
validate_single_line_nonempty "author-email" "$INPUT_AUTHOR_EMAIL"

if [[ -n "$INPUT_BODY" && -n "$INPUT_BODY_FILE" ]]; then
  die "body and body-file are mutually exclusive"
fi
if [[ -n "$INPUT_BODY_FILE" ]]; then
  if has_line_break "$INPUT_BODY_FILE"; then
    die "body-file must be a single line"
  fi
  if [[ "$INPUT_BODY_FILE" == "-" ]]; then
    die "body-file must not be '-'"
  fi
  if [[ ! -f "$INPUT_BODY_FILE" || -L "$INPUT_BODY_FILE" || ! -r "$INPUT_BODY_FILE" ]]; then
    die "body-file must be a readable non-symlink regular file: ${INPUT_BODY_FILE}"
  fi
fi

PATHS=()
if [[ -n "$INPUT_ADD_PATHS" ]]; then
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    line="$(trim_whitespace "$line")"
    [[ -n "$line" ]] || continue
    case "$line" in
      -*) die "add-paths entry must not start with '-': ${line}" ;;
      /*) die "add-paths entry must not be absolute: ${line}" ;;
      :*) die "add-paths entry must not start with ':' (git pathspec magic): ${line}" ;;
      ..|../*|*/..|*/../*) die "add-paths entry must not contain '..' component: ${line}" ;;
      *[[:cntrl:]]*) die "add-paths entry must not contain control characters" ;;
    esac
    PATHS+=("$line")
  done <<< "$INPUT_ADD_PATHS"
  if (( ${#PATHS[@]} == 0 )); then
    die "add-paths contained no valid paths"
  fi
fi

LABELS=()
if [[ -n "$INPUT_LABELS" ]]; then
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    line="$(trim_spaces "$line")"
    [[ -n "$line" ]] || continue
    case "$line" in
      -*) die "label must not start with '-': ${line}" ;;
      *[[:cntrl:]]*) die "label must not contain control characters" ;;
    esac
    LABELS+=("$line")
  done <<< "$INPUT_LABELS"
fi

REPO_SLUG=""
REPO_OWNER=""
resolve_repo_target

# ---------------------------------------------------------------------------
# Phase 2: Temp workspace
# ---------------------------------------------------------------------------

umask 077
TMPDIR_RUN="$(mktemp -d "${TMPDIR:-/tmp}/open-pr.XXXXXX")"
trap 'rm -rf -- "$TMPDIR_RUN"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Phase 3: Stage into isolated index & no-op / close-stale-PR check
# ---------------------------------------------------------------------------

LOCAL_BRANCH="$(git_safe symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
if [[ -n "$LOCAL_BRANCH" && "$LOCAL_BRANCH" != "$BASE" ]]; then
  die "checked-out branch '${LOCAL_BRANCH}' does not match base '${BASE}'; check out '${BASE}' first"
fi

BASE_HEAD_OID="$(git_safe rev-parse --verify HEAD)" || die "could not resolve HEAD commit"
TMP_INDEX="$TMPDIR_RUN/index"
GIT_INDEX_FILE="$TMP_INDEX" git_safe read-tree "$BASE_HEAD_OID"

if (( ${#PATHS[@]} > 0 )); then
  STAGE_PATHS=()
  for p in "${PATHS[@]}"; do
    if [[ -e "$p" || -L "$p" ]]; then
      STAGE_PATHS+=("$p")
    else
      ls_matches="$(GIT_INDEX_FILE="$TMP_INDEX" git_safe ls-files --cached --others -- "$p")"
      if [[ -n "$ls_matches" ]]; then
        STAGE_PATHS+=("$p")
      else
        printf 'open-pr: warning: add-paths entry matched no files in working tree or HEAD, skipping: %s\n' "$p" >&2
      fi
    fi
  done
  if (( ${#STAGE_PATHS[@]} > 0 )); then
    GIT_INDEX_FILE="$TMP_INDEX" git_safe add -A -- "${STAGE_PATHS[@]}"
  fi
else
  GIT_INDEX_FILE="$TMP_INDEX" git_safe add -A
fi

staged_diff_rc=0
GIT_INDEX_FILE="$TMP_INDEX" git_safe diff-index --cached --quiet "$BASE_HEAD_OID" || staged_diff_rc=$?
if (( staged_diff_rc > 1 )); then
  die "git diff-index --cached failed (exit ${staged_diff_rc})"
fi

if (( staged_diff_rc == 0 )); then
  if [[ "$INPUT_DELETE_BRANCH" == "true" && -z "$INPUT_BRANCH_SUFFIX" ]]; then
    find_open_pr
    if [[ -n "$OPEN_PR_NUM" ]]; then
      resolve_remote_head_oid "$BASE"
      BASE_REMOTE_OID="$RESOLVED_REMOTE_OID"
      [[ -n "$BASE_REMOTE_OID" ]] || die "base branch refs/heads/${BASE} not found on origin"
      if [[ "$BASE_HEAD_OID" != "$BASE_REMOTE_OID" ]]; then
        printf 'open-pr: warning: skipping delete-branch close for PR #%s: HEAD (%s) does not match origin/%s (%s)\n' \
          "$OPEN_PR_NUM" "$BASE_HEAD_OID" "$BASE" "$BASE_REMOTE_OID" >&2
        emit_outputs "none" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
        exit 0
      fi
      resolve_remote_head_oid "$BRANCH"
      CLOSE_REMOTE_OID="$RESOLVED_REMOTE_OID"
      if [[ -n "$CLOSE_REMOTE_OID" ]]; then
        if [[ "$CLOSE_REMOTE_OID" != "$OPEN_PR_HEAD_SHA" ]]; then
          die "remote branch refs/heads/${BRANCH} (${CLOSE_REMOTE_OID}) moved since PR #${OPEN_PR_NUM} lookup (${OPEN_PR_HEAD_SHA})"
        fi
        git_net push --no-verify \
          --force-with-lease="refs/heads/${BRANCH}:${OPEN_PR_HEAD_SHA}" \
          origin ":refs/heads/${BRANCH}"
        gh_cmd api --method PATCH "repos/${REPO_SLUG}/pulls/${OPEN_PR_NUM}" -f state=closed >/dev/null
        gh_cmd pr comment "$OPEN_PR_NUM" \
          --body "Closing automatically because no changes remain relative to ${BASE}."
      else
        gh_cmd pr close "$OPEN_PR_NUM" \
          --comment "Closing automatically because no changes remain relative to ${BASE}."
      fi
      emit_outputs "closed" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
      exit 0
    fi
  fi
  emit_outputs "none" "" "" "$BRANCH"
  exit 0
fi

# ---------------------------------------------------------------------------
# Phase 4: Plumbing commit (never mutates HEAD, local branches, or .git/index)
# ---------------------------------------------------------------------------

TREE_OID="$(GIT_INDEX_FILE="$TMP_INDEX" git_safe write-tree)"
printf '%s\n' "$INPUT_COMMIT_MESSAGE" > "$TMPDIR_RUN/commit-msg.txt"
COMMIT_OID="$(
  GIT_AUTHOR_NAME="$INPUT_AUTHOR_NAME" \
  GIT_AUTHOR_EMAIL="$INPUT_AUTHOR_EMAIL" \
  GIT_COMMITTER_NAME="$INPUT_AUTHOR_NAME" \
  GIT_COMMITTER_EMAIL="$INPUT_AUTHOR_EMAIL" \
  git_safe -c commit.gpgsign=false \
    commit-tree "$TREE_OID" -p "$BASE_HEAD_OID" -F "$TMPDIR_RUN/commit-msg.txt"
)"

# ---------------------------------------------------------------------------
# Phase 5: Remote branch check & idempotent push
# ---------------------------------------------------------------------------

OPEN_PR_NUM=""
OPEN_PR_URL=""
OPEN_PR_HEAD_SHA=""
find_open_pr

REMOTE_EXISTS=false
resolve_remote_head_oid "$BRANCH"
REMOTE_OID="$RESOLVED_REMOTE_OID"
if [[ -n "$REMOTE_OID" ]]; then
  REMOTE_EXISTS=true
  is_shallow="$(git_safe rev-parse --is-shallow-repository)" \
    || die "failed to determine whether repository is shallow"
  if [[ "$is_shallow" == "true" ]]; then
    git_net fetch --no-tags --depth=2 origin "refs/heads/$BRANCH"
  else
    git_net fetch --no-tags origin "refs/heads/$BRANCH"
  fi
  fetched_oid="$(git_safe rev-parse FETCH_HEAD)"
  if [[ "$fetched_oid" != "$REMOTE_OID" ]]; then
    die "remote branch refs/heads/${BRANCH} moved concurrently during fetch (expected ${REMOTE_OID}, fetched ${fetched_oid})"
  fi
fi

NEED_PUSH=true
if [[ "$REMOTE_EXISTS" == "true" && -n "$OPEN_PR_NUM" ]]; then
  REMOTE_PARENT="$(git_safe rev-parse --verify "${REMOTE_OID}^" 2>/dev/null || true)"
  if [[ -n "$REMOTE_PARENT" ]] && ! git_safe rev-parse --verify "${REMOTE_OID}^2" >/dev/null 2>&1; then
    if (( ${#PATHS[@]} > 0 )); then
      remote_diff_rc=0
      git_safe diff-tree --quiet -r "$REMOTE_OID" "$COMMIT_OID" -- "${PATHS[@]}" || remote_diff_rc=$?
      if (( remote_diff_rc > 1 )); then
        die "git diff-tree against remote branch failed (exit ${remote_diff_rc})"
      fi
      if (( remote_diff_rc == 0 )); then
        base_diff_rc=0
        git_safe diff-tree --quiet -r "$REMOTE_PARENT" "$BASE_HEAD_OID" -- "${PATHS[@]}" || base_diff_rc=$?
        if (( base_diff_rc > 1 )); then
          die "git diff-tree against remote branch parent failed (exit ${base_diff_rc})"
        fi
        if (( base_diff_rc == 0 )); then
          NEED_PUSH=false
        fi
      fi
    else
      remote_tree_oid="$(git_safe rev-parse "${REMOTE_OID}^{tree}")"
      remote_parent_tree_oid="$(git_safe rev-parse "${REMOTE_PARENT}^{tree}")"
      base_head_tree_oid="$(git_safe rev-parse "${BASE_HEAD_OID}^{tree}")"
      if [[ "$remote_tree_oid" == "$TREE_OID" && "$remote_parent_tree_oid" == "$base_head_tree_oid" ]]; then
        NEED_PUSH=false
      fi
    fi
  fi
fi

if [[ "$NEED_PUSH" == "true" ]]; then
  if [[ "$REMOTE_EXISTS" == "true" ]]; then
    git_net push --no-verify --force-with-lease="refs/heads/$BRANCH:$REMOTE_OID" origin "${COMMIT_OID}:refs/heads/$BRANCH"
  else
    git_net push --no-verify origin "${COMMIT_OID}:refs/heads/$BRANCH"
  fi
fi

# ---------------------------------------------------------------------------
# Phase 6: Create or update PR
# ---------------------------------------------------------------------------

if [[ -n "$INPUT_BODY_FILE" ]]; then
  BODY_PATH="$INPUT_BODY_FILE"
else
  BODY_PATH="$TMPDIR_RUN/pr-body.md"
  printf '%s' "$INPUT_BODY" > "$BODY_PATH"
fi

if [[ -z "$OPEN_PR_NUM" ]]; then
  create_args=(
    pr create
    --base "$BASE"
    --head "$BRANCH"
    --title "$INPUT_TITLE"
    --body-file "$BODY_PATH"
  )
  if [[ "$INPUT_DRAFT" == "true" ]]; then
    create_args+=(--draft)
  fi

  create_out="$(gh_cmd "${create_args[@]}")"
  PR_URL="$(printf '%s\n' "$create_out" | awk '
    NF { line = $0 }
    END {
      sub(/\r$/, "", line)
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      print line
    }
  ')"
  [[ -n "$PR_URL" ]] || die "gh pr create did not return a pull request URL"
  if has_line_break "$PR_URL"; then
    die "unexpected multiline pull request URL from gh pr create"
  fi
  case "$PR_URL" in
    http://*|https://*) ;;
    *) die "gh pr create returned unexpected pull request URL: ${PR_URL}" ;;
  esac

  tail_seg=""
  if [[ "$PR_URL" == */* ]]; then
    tail_seg="${PR_URL##*/}"
  fi
  case "$tail_seg" in
    ''|*[!0-9]*)
      PR_NUM="$(gh_cmd pr view --json number --jq '.number' -- "$PR_URL")"
      PR_NUM="${PR_NUM%$'\r'}"
      ;;
    *)
      PR_NUM="$tail_seg"
      ;;
  esac
  case "$PR_NUM" in
    ''|*[!0-9]*) die "could not determine pull request number from gh pr create output" ;;
  esac

  if (( ${#LABELS[@]} > 0 )); then
    apply_labels "$PR_NUM"
  fi

  emit_outputs "created" "$PR_NUM" "$PR_URL" "$BRANCH"
  exit 0
fi

diff_out="$(
  INPUT_TITLE="$INPUT_TITLE" python3 -I - "$TMPDIR_RUN/open-pr.json" "$BODY_PATH" "${LABELS[@]+"${LABELS[@]}"}" <<'PY'
import json
import os
import sys

pr_path = sys.argv[1]
body_path = sys.argv[2]
requested_labels = sys.argv[3:]

with open(pr_path, "r", encoding="utf-8") as fh:
    pr = json.load(fh)
with open(body_path, "r", encoding="utf-8") as fh:
    desired_body = fh.read().replace("\r\n", "\n")

desired_title = os.environ["INPUT_TITLE"]
existing_title = pr.get("title")
if existing_title is None:
    existing_title = ""
existing_body = pr.get("body")
if existing_body is None:
    existing_body = ""
existing_body = existing_body.replace("\r\n", "\n")

meta_changed = (existing_title != desired_title) or (existing_body != desired_body)

raw_labels = pr.get("labels") or []
existing_labels = set()
for item in raw_labels:
    if isinstance(item, dict):
        name = item.get("name")
        if isinstance(name, str):
            existing_labels.add(name.casefold())
    elif isinstance(item, str):
        existing_labels.add(item.casefold())

labels_missing = any(lbl.casefold() not in existing_labels for lbl in requested_labels)

print("true" if meta_changed else "false")
print("true" if labels_missing else "false")
PY
)"
META_CHANGED="${diff_out%%$'\n'*}"
LABELS_MISSING="${diff_out#*$'\n'}"

if [[ "$META_CHANGED" == "true" ]]; then
  gh_cmd pr edit "$OPEN_PR_NUM" --title "$INPUT_TITLE" --body-file "$BODY_PATH"
fi

if [[ "$LABELS_MISSING" == "true" ]]; then
  apply_labels "$OPEN_PR_NUM"
fi

if [[ "$NEED_PUSH" == "true" || "$META_CHANGED" == "true" || "$LABELS_MISSING" == "true" ]]; then
  emit_outputs "updated" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
else
  emit_outputs "none" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
fi
