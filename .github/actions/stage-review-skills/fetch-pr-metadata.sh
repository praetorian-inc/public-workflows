#!/usr/bin/env bash
# Fetch and sanitize PR metadata for read-only Claude PR review.
#
# Queries GitHub's GraphQL `pullRequest.bodyText` rendered plain text rather
# than running a client-side Markdown/HTML sanitizer. GitHub's server-side
# cmark-gfm + HTML sanitizer already strips HTML comments, hidden tags and
# attributes, and CommonMark §4.7 link reference definitions to match what
# human reviewers see (eliminating parser differentials). Raw Markdown `body`
# is never requested over the wire; on API or validation failure, the offline
# fallback reads only title/author lazily from $GITHUB_EVENT_PATH and fails
# closed with an empty `body`.
#
# Inputs (env):
#   GH_TOKEN          - GitHub token for `gh api graphql` (optional; fails closed on body)
#   REPO              - owner/repo for `gh api graphql` (strictly validated)
#   PR_NUMBER         - positive integer pull request number (strictly validated)
#   GITHUB_EVENT_PATH - Actions event payload JSON for lazy title/author fallback (optional)
#   DEST              - output JSON path (default: .claude-review/pr-metadata.json)

set -euo pipefail

DEST="${DEST:-.claude-review/pr-metadata.json}"
mkdir -p -- "$(dirname -- "$DEST")"

raw_meta="$(mktemp)"
cleanup() {
  rm -f -- "${raw_meta:-}"
}
trap cleanup EXIT

repo_val="${REPO:-}"
pr_val="${PR_NUMBER:-}"
repo_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
pr_re='^[1-9][0-9]*$'
repo_owner="${repo_val%%/*}"
repo_name="${repo_val#*/}"

if [[ "$repo_val" =~ $repo_re ]] \
  && [[ "$repo_owner" != "." && "$repo_owner" != ".." ]] \
  && [[ "$repo_name" != "." && "$repo_name" != ".." ]] \
  && [[ "$pr_val" =~ $pr_re ]] \
  && command -v gh >/dev/null 2>&1; then
  # shellcheck disable=SC2016
  if ! gh api graphql \
    -f query='query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { title bodyText author { login } changedFiles additions deletions } } }' \
    -f owner="$repo_owner" \
    -f name="$repo_name" \
    -F number="$pr_val" \
    > "$raw_meta" 2>/dev/null; then
    rm -f -- "$raw_meta"
    echo "::warning::Could not fetch PR metadata via gh api graphql; falling back to event payload fields (body omitted fail-closed)."
  fi
else
  rm -f -- "$raw_meta"
  echo "::warning::Skipped gh api graphql PR metadata fetch (invalid REPO/PR_NUMBER or gh unavailable); falling back to event payload fields (body omitted fail-closed)."
fi

RAW_META="$raw_meta" DEST="$DEST" python3 -I - <<'PY'
import json
import os
import re
import unicodedata

MAX_SANITIZE_CHARS = 65536
NON_SAFE_RE = re.compile(r"[^\x09\x0a\x20-\x7e]+")
EXTRA_INVISIBLE = frozenset({"\u034f", "\u180e", "\u115f", "\u1160", "\u3164", "\uffa0"})


def is_invisible(ch):
    if ch in ("\n", "\t"):
        return False
    cp = ord(ch)
    return (
        ch in EXTRA_INVISIBLE
        or unicodedata.category(ch) in ("Cc", "Cf", "Cs")
        or 0xFE00 <= cp <= 0xFE0F
        or 0xE0100 <= cp <= 0xE01EF
    )


def strip_invisible_chunk(match):
    return "".join(ch for ch in match.group(0) if not is_invisible(ch))


def sanitize_text(value):
    if not isinstance(value, str):
        return ""
    text = (
        value[:MAX_SANITIZE_CHARS]
        .replace("\r\n", "\n")
        .replace("\r", "\n")
        .replace("\u2028", "\n")
        .replace("\u2029", "\n")
    )
    if NON_SAFE_RE.search(text) is not None:
        text = NON_SAFE_RE.sub(strip_invisible_chunk, text)
    return text


def opt_int(value):
    return value if type(value) is int else None


def extract_graphql_pr(parsed):
    if not isinstance(parsed, dict) or parsed.get("errors"):
        return None
    data = parsed.get("data")
    if not isinstance(data, dict):
        return None
    repo = data.get("repository")
    if not isinstance(repo, dict):
        return None
    pr = repo.get("pullRequest")
    if not isinstance(pr, dict) or not isinstance(pr.get("bodyText"), str):
        return None
    return pr


def load_event_pr():
    ev_path = os.environ.get("GITHUB_EVENT_PATH", "")
    if not ev_path or not os.path.isfile(ev_path):
        return {}
    try:
        with open(ev_path, "r", encoding="utf-8") as fh:
            ev = json.load(fh)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
        return {}
    pr = ev.get("pull_request") if isinstance(ev, dict) else None
    return pr if isinstance(pr, dict) else {}


def event_author_login(ev_pr):
    ev_user = ev_pr.get("user")
    return (
        ev_user.get("login", "")
        if isinstance(ev_user, dict) and isinstance(ev_user.get("login"), str)
        else ""
    )


raw_path = os.environ.get("RAW_META", "")
dest_path = os.environ.get("DEST", ".claude-review/pr-metadata.json")
pr_meta = None
if raw_path and os.path.isfile(raw_path):
    try:
        with open(raw_path, "r", encoding="utf-8") as fh:
            pr_meta = extract_graphql_pr(json.load(fh))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
        pr_meta = None

if pr_meta is None:
    if raw_path and os.path.isfile(raw_path):
        print(
            "::warning::PR metadata from gh api graphql was invalid or incomplete; falling back to event payload fields (body omitted fail-closed)."
        )
    ev_pr = load_event_pr()
    out = {
        "title": sanitize_text(ev_pr.get("title", "")),
        "body": "",
        "author": {"login": sanitize_text(event_author_login(ev_pr))},
        "changedFiles": None,
        "additions": None,
        "deletions": None,
    }
else:
    author = pr_meta.get("author")
    if isinstance(author, dict) and isinstance(author.get("login"), str):
        author_login = author["login"]
    else:
        author_login = event_author_login(load_event_pr())
    out = {
        "title": sanitize_text(pr_meta.get("title", "")),
        "body": sanitize_text(pr_meta["bodyText"]),
        "author": {"login": sanitize_text(author_login)},
        "changedFiles": opt_int(pr_meta.get("changedFiles")),
        "additions": opt_int(pr_meta.get("additions")),
        "deletions": opt_int(pr_meta.get("deletions")),
    }

with open(dest_path, "w", encoding="utf-8") as fh:
    json.dump(out, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
PY
