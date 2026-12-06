#!/usr/bin/env bash
# First-party composite action implementation for .github/actions/open-pr.
#
# Commits working-tree changes on top of HEAD (works on detached HEAD), pushes
# to origin using ephemeral memory-only Git auth (compatible with
# actions/checkout persist-credentials: false), and idempotently opens,
# updates, or closes a pull request via gh.
#
# Fail-closed: all inputs and target repository identity are validated before
# any git or gh mutation.
# Compatible with both Bash 3.2 (macOS) and Bash 5+ (Ubuntu runners).
set -euo pipefail

# Defaults apply only when a variable is unset (direct CLI/test invocations);
# explicitly empty strings are preserved so fail-closed validation catches them.
INPUT_TOKEN="${INPUT_TOKEN-}"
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
  if ! git check-ref-format "refs/heads/${val}" >/dev/null 2>&1; then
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

# Ephemeral, memory-only Git auth: clears any persisted extraheader/helper and
# delegates solely to gh auth git-credential using GH_TOKEN from env.
git_net() {
  git \
    -c 'http.https://github.com/.extraheader=' \
    -c 'credential.helper=' \
    -c 'credential.helper=!gh auth git-credential' \
    "$@"
}

# Deterministically resolve target repository (owner/repo) from GH_REPO, origin
# remote URL, or GITHUB_REPOSITORY, and export GH_REPO so all gh commands target
# origin unambiguously even when additional remotes (e.g., upstream) exist.
resolve_repo_target() {
  local origin_url=""
  origin_url="$(git remote get-url origin 2>/dev/null || true)"
  local resolved=""
  resolved="$(
    GH_REPO_ENV="${GH_REPO:-}" \
    ORIGIN_URL="$origin_url" \
    GITHUB_REPOSITORY_ENV="${GITHUB_REPOSITORY:-}" \
    python3 -I - <<'PY'
import os
import re
from urllib.parse import urlsplit

SEG_RE = re.compile(r"^[A-Za-z0-9._-]+$")
HOST_RE = re.compile(r"^[A-Za-z0-9.-]+$")
SCP_RE = re.compile(r"^[^/:@]+@([A-Za-z0-9.-]+):(.+)$")


def valid_seg(value):
    return bool(SEG_RE.match(value)) and value not in (".", "..")


def valid_host(value):
    return bool(HOST_RE.match(value)) and value not in (".", "..")


def validate_owner_repo(owner, repo, source):
    if not valid_seg(owner) or not valid_seg(repo):
        raise SystemExit(f"invalid owner/repo from {source}")
    return owner, repo


def parse_gh_repo(value):
    if "\n" in value or "\r" in value:
        raise SystemExit("GH_REPO must be a single line")
    parts = value.split("/")
    if len(parts) == 2:
        owner, repo = validate_owner_repo(parts[0], parts[1], "GH_REPO")
        return f"{owner}/{repo}", owner, f"{owner}/{repo}"
    if len(parts) == 3:
        host, owner, repo = parts
        if not valid_host(host):
            raise SystemExit("invalid host in GH_REPO")
        owner, repo = validate_owner_repo(owner, repo, "GH_REPO")
        return f"{owner}/{repo}", owner, f"{host}/{owner}/{repo}"
    raise SystemExit("GH_REPO must be [HOST/]OWNER/REPO")


def parse_remote_path(path, host):
    cleaned = path.lstrip("/")
    if cleaned.endswith("/"):
        cleaned = cleaned[:-1]
    if cleaned.endswith(".git"):
        cleaned = cleaned[:-4]
    parts = cleaned.split("/")
    if len(parts) != 2:
        raise SystemExit("origin remote URL path must be owner/repo")
    owner, repo = validate_owner_repo(parts[0], parts[1], "origin remote URL")
    if not valid_host(host):
        raise SystemExit("invalid host in origin remote URL")
    slug = f"{owner}/{repo}"
    gh_repo = slug if host.lower() == "github.com" else f"{host}/{slug}"
    return slug, owner, gh_repo


def parse_origin_url(url):
    if not url:
        return None
    if "\n" in url or "\r" in url:
        raise SystemExit("origin remote URL must be a single line")
    if url.startswith(("https://", "http://", "ssh://")):
        parsed = urlsplit(url)
        host = parsed.hostname or ""
        if not host:
            raise SystemExit("origin remote URL missing host")
        return parse_remote_path(parsed.path, host)
    match = SCP_RE.match(url)
    if match:
        return parse_remote_path(match.group(2), match.group(1))
    return None


gh_repo_env = os.environ.get("GH_REPO_ENV", "")
origin_url = os.environ.get("ORIGIN_URL", "")
github_repo_env = os.environ.get("GITHUB_REPOSITORY_ENV", "")

if gh_repo_env:
    slug, owner, gh_repo = parse_gh_repo(gh_repo_env)
else:
    parsed_origin = parse_origin_url(origin_url)
    if parsed_origin is not None:
        slug, owner, gh_repo = parsed_origin
    elif github_repo_env:
        if "\n" in github_repo_env or "\r" in github_repo_env:
            raise SystemExit("GITHUB_REPOSITORY must be a single line")
        parts = github_repo_env.split("/")
        if len(parts) != 2:
            raise SystemExit("GITHUB_REPOSITORY must be owner/repo")
        owner, repo = validate_owner_repo(parts[0], parts[1], "GITHUB_REPOSITORY")
        slug = f"{owner}/{repo}"
        gh_repo = slug
    else:
        raise SystemExit(
            "could not resolve target repository from GH_REPO, origin remote, or GITHUB_REPOSITORY"
        )

print(slug)
print(owner)
print(gh_repo)
PY
  )"

  local rest=""
  REPO_SLUG="${resolved%%$'\n'*}"
  rest="${resolved#*$'\n'}"
  REPO_OWNER="${rest%%$'\n'*}"
  GH_REPO="${rest#*$'\n'}"
  export GH_REPO
}

# Query open same-repo PR via REST pulls endpoint using server-side
# head="${REPO_OWNER}:${BRANCH}" filtering so fork PRs cannot crowd out results.
find_open_pr() {
  local raw_json=""
  local parsed=""
  OPEN_PR_NUM=""
  OPEN_PR_URL=""
  rm -f -- "$TMPDIR_RUN/open-pr.json"

  raw_json="$(gh api --method GET "repos/${REPO_SLUG}/pulls" \
    -f state=open \
    -f base="$BASE" \
    -f head="${REPO_OWNER}:${BRANCH}" \
    -f per_page=100)"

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
    "title": "" if title is None else title,
    "body": "" if body is None else body,
    "labels": norm_labels,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(normalized, fh)

print(num)
print(html_url)
PY
  )"

  if [[ -n "$parsed" ]]; then
    OPEN_PR_NUM="${parsed%%$'\n'*}"
    OPEN_PR_URL="${parsed#*$'\n'}"
    case "$OPEN_PR_NUM" in
      ''|*[!0-9]*) die "invalid PR number from pulls API: ${OPEN_PR_NUM}" ;;
    esac
    case "$OPEN_PR_URL" in
      http://*|https://*) ;;
      *) die "invalid PR url from pulls API: ${OPEN_PR_URL}" ;;
    esac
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
  gh api --method POST "repos/${REPO_SLUG}/issues/${pr_num}/labels" --input "$TMPDIR_RUN/labels.json" >/dev/null
}

# ---------------------------------------------------------------------------
# Phase 1: Fail-closed input validation (before any git or gh mutation)
# ---------------------------------------------------------------------------

[[ -n "$INPUT_TOKEN" ]] || die "token must not be empty"
if has_line_break "$INPUT_TOKEN"; then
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
# Phase 2: Ephemeral auth & temp workspace
# ---------------------------------------------------------------------------

export GH_TOKEN="$INPUT_TOKEN"
export GH_PROMPT_DISABLED=1
export GH_NO_UPDATE_NOTIFIER=1
export GIT_TERMINAL_PROMPT=0

umask 077
TMPDIR_RUN="$(mktemp -d "${TMPDIR:-/tmp}/open-pr.XXXXXX")"
trap 'rm -rf -- "$TMPDIR_RUN"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Phase 3: Stage changes & no-op / close-stale-PR check
# ---------------------------------------------------------------------------

if (( ${#PATHS[@]} > 0 )); then
  git add -A -- "${PATHS[@]}"
else
  git add -A
fi

staged_diff_rc=0
git diff --cached --quiet || staged_diff_rc=$?
if (( staged_diff_rc > 1 )); then
  die "git diff --cached failed (exit ${staged_diff_rc})"
fi

if (( staged_diff_rc == 0 )); then
  if [[ "$INPUT_DELETE_BRANCH" == "true" && -z "$INPUT_BRANCH_SUFFIX" ]]; then
    find_open_pr
    if [[ -n "$OPEN_PR_NUM" ]]; then
      gh pr close "$OPEN_PR_NUM" --delete-branch \
        --comment "Closing automatically because the branch no longer differs from ${BASE}."
      emit_outputs "closed" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
      exit 0
    fi
  fi
  emit_outputs "none" "" "" "$BRANCH"
  exit 0
fi

# ---------------------------------------------------------------------------
# Phase 4: Local commit (works on detached HEAD)
# ---------------------------------------------------------------------------

printf '%s\n' "$INPUT_COMMIT_MESSAGE" > "$TMPDIR_RUN/commit-msg.txt"
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
git \
  -c "user.name=$INPUT_AUTHOR_NAME" \
  -c "user.email=$INPUT_AUTHOR_EMAIL" \
  -c commit.gpgsign=false \
  commit -F "$TMPDIR_RUN/commit-msg.txt"

# ---------------------------------------------------------------------------
# Phase 5: Remote branch check & idempotent push
# ---------------------------------------------------------------------------

OPEN_PR_NUM=""
OPEN_PR_URL=""
find_open_pr

REMOTE_EXISTS=false
REMOTE_OID=""
REMOTE_RAW="$(git_net ls-remote --heads origin "refs/heads/$BRANCH")"
if [[ -n "$REMOTE_RAW" ]]; then
  REMOTE_OID="$(printf '%s\n' "$REMOTE_RAW" | awk -v ref="refs/heads/${BRANCH}" '$2 == ref { print $1 }')"
fi
if [[ -n "$REMOTE_OID" ]]; then
  if has_line_break "$REMOTE_OID"; then
    die "unexpected multiple ls-remote matches for refs/heads/${BRANCH}"
  fi
  REMOTE_EXISTS=true
  case "$REMOTE_OID" in
    ''|*[!0-9a-fA-F]*) die "unexpected ls-remote OID for refs/heads/${BRANCH}" ;;
  esac
  if (( ${#REMOTE_OID} != 40 && ${#REMOTE_OID} != 64 )); then
    die "unexpected ls-remote OID length for refs/heads/${BRANCH}"
  fi
  git_net fetch --no-tags --depth=1 origin "refs/heads/$BRANCH"
  fetched_oid="$(git rev-parse FETCH_HEAD)"
  if [[ "$fetched_oid" != "$REMOTE_OID" ]]; then
    die "remote branch refs/heads/${BRANCH} moved concurrently during fetch (expected ${REMOTE_OID}, fetched ${fetched_oid})"
  fi
fi

NEED_PUSH=true
if [[ "$REMOTE_EXISTS" == "true" && -n "$OPEN_PR_NUM" ]]; then
  if (( ${#PATHS[@]} > 0 )); then
    remote_diff_rc=0
    git diff --quiet "$REMOTE_OID" HEAD -- "${PATHS[@]}" || remote_diff_rc=$?
    if (( remote_diff_rc == 0 )); then
      NEED_PUSH=false
    elif (( remote_diff_rc > 1 )); then
      die "git diff against remote branch failed (exit ${remote_diff_rc})"
    fi
  else
    if [[ "$(git rev-parse "${REMOTE_OID}^{tree}")" == "$(git rev-parse 'HEAD^{tree}')" ]]; then
      NEED_PUSH=false
    fi
  fi
fi

if [[ "$NEED_PUSH" == "true" ]]; then
  if [[ "$REMOTE_EXISTS" == "true" ]]; then
    git_net push --force-with-lease="refs/heads/$BRANCH:$REMOTE_OID" origin "HEAD:refs/heads/$BRANCH"
  else
    git_net push origin "HEAD:refs/heads/$BRANCH"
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

  create_out="$(gh "${create_args[@]}")"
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
      PR_NUM="$(gh pr view --json number --jq '.number' -- "$PR_URL")"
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
  gh pr edit "$OPEN_PR_NUM" --title "$INPUT_TITLE" --body-file "$BODY_PATH"
fi

if [[ "$LABELS_MISSING" == "true" ]]; then
  apply_labels "$OPEN_PR_NUM"
fi

if [[ "$NEED_PUSH" == "true" || "$META_CHANGED" == "true" || "$LABELS_MISSING" == "true" ]]; then
  emit_outputs "updated" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
else
  emit_outputs "none" "$OPEN_PR_NUM" "$OPEN_PR_URL" "$BRANCH"
fi
