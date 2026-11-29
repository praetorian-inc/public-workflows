#!/usr/bin/env bash
# Fetch and sanitize PR metadata for read-only Claude PR review.
#
# Queries PR metadata via `gh pr view` into a temporary file, falls back lazily
# to the GitHub Actions event payload ($GITHUB_EVENT_PATH) if the CLI call
# fails or returns invalid JSON, sanitizes untrusted text fields with a
# single-pass CommonMark-aware linear-time scanner that preserves visible
# single-line Markdown code spans and fenced code blocks while stripping HTML
# blocks (CommonMark §4.6 Types 1-7, including blockquote/list container
# prefixes), inline HTML comments/tags/PIs/CDATA/declarations (respecting
# quoted attributes), and invisible/control/bidi characters, and writes the
# result to $DEST.
#
# Inputs (env):
#   GH_TOKEN          - GitHub token for `gh pr view` (optional; falls back on failure)
#   REPO              - owner/repo for `gh pr view`
#   PR_NUMBER         - pull request number for `gh pr view`
#   GITHUB_EVENT_PATH - Actions event payload JSON for lazy fallback (optional)
#   DEST              - output JSON path (default: .claude-review/pr-metadata.json)

set -euo pipefail

DEST="${DEST:-.claude-review/pr-metadata.json}"
mkdir -p -- "$(dirname -- "$DEST")"

raw_meta="$(mktemp)"
cleanup() {
  rm -f -- "${raw_meta:-}"
}
trap cleanup EXIT

if ! command -v gh >/dev/null 2>&1 || ! gh pr view "${PR_NUMBER:-}" --repo "${REPO:-}" \
  --json title,body,author,changedFiles,additions,deletions \
  > "$raw_meta" 2>/dev/null; then
  rm -f -- "$raw_meta"
  echo "::warning::Could not fetch PR metadata via gh pr view; falling back to event payload fields."
fi

RAW_META="$raw_meta" DEST="$DEST" python3 -I - <<'PY'
import json
import os
import re
import unicodedata

MAX_SANITIZE_CHARS = 65536
MAX_SANITIZE_PASSES = 8
AUTOLINK_RE = re.compile(r"<(https?://[^\s<>\"'`]+(?<!--))>")
BACKTICK_RUN_RE = re.compile(r"`+")
NON_SAFE_RE = re.compile(r"[^\x09\x0a\x20-\x7e]+")
TOKEN_NO_CLOSE_RE = re.compile(r"^ {0,3}(?:`{3,}|~{3,})|[<`]", re.MULTILINE)
TOKEN_WITH_CLOSE_RE = re.compile(r"^ {0,3}(?:`{3,}|~{3,})|[<`]|-{2,}", re.MULTILINE)
RAW_NO_CLOSE_RE = re.compile(r"<")
RAW_WITH_CLOSE_RE = re.compile(r"<|-{2,}")
TAG_DELIM_RE = re.compile(r'[<>"\']')
HTML_TYPE1_RE = re.compile(r"<(pre|script|style|textarea)(?=[\s>]|$)", re.IGNORECASE)
TYPE1_CLOSE_RES = {
    t: re.compile(rf"</{t}>", re.IGNORECASE)
    for t in ("pre", "script", "style", "textarea")
}
BLANK_LINE_RE = re.compile(r"\n[ \t]*(?:\n|$)")
EXTRA_INVISIBLE = frozenset({"\u034f", "\u180e"})
UNCLOSED_MARKER = "[unclosed HTML stripped]"


def strip_invisible_chunk(match):
    return "".join(
        ch
        for ch in match.group(0)
        if ch not in EXTRA_INVISIBLE and unicodedata.category(ch) not in ("Cc", "Cf")
    )


def append_unclosed_marker(out):
    last_ch = ""
    for chunk in reversed(out):
        if chunk:
            last_ch = chunk[-1]
            break
    if last_ch and not last_ch.isspace():
        out.append(" " + UNCLOSED_MARKER)
    else:
        out.append(UNCLOSED_MARKER)


def find_tag_end(s, start, last_gt, dead_k):
    """Find closing '>' of an HTML/XML tag, skipping quoted attribute values.

    Returns the index of '>' or -1 if unclosed or interrupted by an unquoted '<'.
    dead_k caches quote-open positions already proven to return -1, keeping total
    work strictly O(N) across all calls in a pass.
    """
    if start > last_gt:
        return -1
    k = start
    visited = []
    while k <= last_gt:
        m = TAG_DELIM_RE.search(s, k)
        if m is None or m.start() > last_gt:
            if visited:
                dead_k.update(visited)
            return -1
        ch = m.group(0)
        if ch == ">":
            return m.start()
        if ch == "<":
            if visited:
                dead_k.update(visited)
            return -1
        q_pos = m.start()
        if q_pos in dead_k:
            if visited:
                dead_k.update(visited)
            return -1
        visited.append(q_pos)
        q_end = s.find(ch, m.end())
        if q_end == -1 or q_end > last_gt:
            dead_k.update(visited)
            return -1
        k = q_end + 1
    if visited:
        dead_k.update(visited)
    return -1


def parse_container_prefix(s, line_start, pos):
    """Return (is_container_prefix, bq_depth) for s[line_start:pos].

    Accepts repeated leading spaces/tabs (including list-continuation indents)
    plus CommonMark blockquote ('>') and list-item ('-'/'+'/'*', or 1..9 ASCII
    digits + '.'/')') markers.
    """
    k = line_start
    bq_depth = 0
    while True:
        while k < pos and s[k] in (" ", "\t"):
            k += 1
        if k == pos:
            return True, bq_depth
        ch = s[k]
        if ch == ">":
            bq_depth += 1
            k += 1
            if k < pos and s[k] in (" ", "\t"):
                k += 1
            continue
        if ch in ("-", "+", "*"):
            k += 1
            if k < pos and s[k] in (" ", "\t"):
                while k < pos and s[k] in (" ", "\t"):
                    k += 1
                continue
            return False, 0
        if ch.isascii() and ch.isdigit():
            d_start = k
            while k < pos and k - d_start < 9 and s[k].isascii() and s[k].isdigit():
                k += 1
            if k < pos and s[k] in (".", ")"):
                k += 1
                if k < pos and s[k] in (" ", "\t"):
                    while k < pos and s[k] in (" ", "\t"):
                        k += 1
                    continue
            return False, 0
        return False, 0


def find_blank_line(s, j, bq_depth):
    """Return the offset of the '\\n' preceding the next blank line (or len(s))."""
    if bq_depth == 0:
        bm = BLANK_LINE_RE.search(s, j)
        return len(s) if bm is None else bm.start()
    n = len(s)
    nl = s.find("\n", j)
    while nl != -1:
        k = nl + 1
        line_end = s.find("\n", k)
        stop = n if line_end == -1 else line_end
        bqs = 0
        while k < stop and bqs < bq_depth:
            while k < stop and s[k] in (" ", "\t"):
                k += 1
            if k < stop and s[k] == ">":
                bqs += 1
                k += 1
                if k < stop and s[k] in (" ", "\t"):
                    k += 1
            else:
                break
        while k < stop and s[k] in (" ", "\t"):
            k += 1
        if k == stop:
            return nl
        nl = line_end
    return n


def consume_html_at(s, pos, n, last_gt, out, dead_k):
    """Consume an HTML construct at s[pos] == '<'; returns (next_i, unclosed)."""
    if pos + 1 >= n:
        out.append("<")
        return pos + 1, False
    c1 = s[pos + 1]

    if c1 == "!":
        # Type 2: HTML comment <!-- ... -->
        if s.startswith("<!--", pos):
            end = s.find("-->", pos + 4) if pos + 4 <= last_gt - 2 else -1
            if end != -1:
                return end + 3, False
            append_unclosed_marker(out)
            return n, True

        # Type 5: CDATA section <![CDATA[ ... ]]> (checked before Type 4)
        if s.startswith("<![CDATA[", pos):
            end = s.find("]]>", pos + 9) if pos + 9 <= last_gt - 2 else -1
            if end != -1:
                return end + 3, False
            append_unclosed_marker(out)
            return n, True

        # Type 4: Declaration <![A-Za-z] ... >
        if pos + 2 < n and s[pos + 2].isascii() and s[pos + 2].isalpha():
            end = s.find(">", pos + 3) if pos + 3 <= last_gt else -1
            if end != -1:
                return end + 1, False
            append_unclosed_marker(out)
            return n, True

        out.append("<")
        return pos + 1, False

    # Type 3: Processing instruction <? ... ?>
    if c1 == "?":
        end = s.find("?>", pos + 2) if pos + 2 <= last_gt - 1 else -1
        if end != -1:
            return end + 2, False
        append_unclosed_marker(out)
        return n, True

    # Types 6 & 7 / inline HTML/XML tag </?[A-Za-z_] ... >
    nxt = pos + (2 if c1 == "/" else 1)
    if nxt < n and s[nxt].isascii() and (s[nxt].isalpha() or s[nxt] == "_"):
        end = find_tag_end(s, nxt + 1, last_gt, dead_k)
        if end != -1:
            return end + 1, False
        if (
            pos > 0
            and s[pos - 1].isascii()
            and (s[pos - 1].isalnum() or s[pos - 1] in "_)]")
        ):
            out.append("<")
            return pos + 1, False
        append_unclosed_marker(out)
        return n, True

    out.append("<")
    return pos + 1, False


def detect_html_block_end(s, j, n, last_gt, bq_depth):
    """Return block_end if s[j:] starts a CommonMark section 4.6 HTML block, else -1."""
    # Type 1: <pre>, <script>, <style>, <textarea> (case-insensitive)
    m1 = HTML_TYPE1_RE.match(s, j)
    if m1 is not None:
        tag = m1.group(1).lower()
        cm = TYPE1_CLOSE_RES[tag].search(s, j)
        if cm is None:
            return n
        nl = s.find("\n", cm.end())
        return n if nl == -1 else nl + 1

    # Type 2: <!-- ... -->
    if s.startswith("<!--", j):
        end = s.find("-->", j + 4) if j + 4 <= last_gt - 2 else -1
        if end == -1:
            return n
        nl = s.find("\n", end + 3)
        return n if nl == -1 else nl + 1

    # Type 3: <? ... ?>
    if s.startswith("<?", j):
        end = s.find("?>", j + 2) if j + 2 <= last_gt - 1 else -1
        if end == -1:
            return n
        nl = s.find("\n", end + 2)
        return n if nl == -1 else nl + 1

    # Type 5: <![CDATA[ ... ]]> (checked before Type 4)
    if s.startswith("<![CDATA[", j):
        end = s.find("]]>", j + 9) if j + 9 <= last_gt - 2 else -1
        if end == -1:
            return n
        nl = s.find("\n", end + 3)
        return n if nl == -1 else nl + 1

    # Type 4: <![A-Za-z] ... >
    if (
        j + 2 < n
        and s[j + 1] == "!"
        and s[j + 2].isascii()
        and s[j + 2].isalpha()
    ):
        end = s.find(">", j + 3) if j + 3 <= last_gt else -1
        if end == -1:
            return n
        nl = s.find("\n", end + 1)
        return n if nl == -1 else nl + 1

    # Types 6 & 7: any other </?[A-Za-z_] -> ends at start of next blank line
    nxt = j + (2 if j + 1 < n and s[j + 1] == "/" else 1)
    if nxt < n and s[nxt].isascii() and (s[nxt].isalpha() or s[nxt] == "_"):
        return find_blank_line(s, j, bq_depth)

    return -1


def strip_raw_html_pass(s, strip_stray_closers=False):
    if "<" not in s and (not strip_stray_closers or "-->" not in s):
        return s, False
    last_gt = s.rfind(">")
    dead_k = set()
    token_re = RAW_WITH_CLOSE_RE if strip_stray_closers else RAW_NO_CLOSE_RE
    out = []
    i = 0
    n = len(s)
    while i < n:
        m = token_re.search(s, i)
        if m is None:
            out.append(s[i:])
            break
        pos = m.start()
        if pos > i:
            out.append(s[i:pos])
        tok = m.group(0)
        if tok == "<":
            i, unclosed = consume_html_at(s, pos, n, last_gt, out, dead_k)
            if unclosed:
                return "".join(out), True
        else:
            end = m.end()
            if end < n and s[end] == ">":
                i = end + 1
            else:
                out.append(tok)
                i = end
    return "".join(out), False


def strip_raw_html(block):
    """Sanitize a raw HTML block slice (honoring NO backticks or fences)."""
    text = block
    for _ in range(MAX_SANITIZE_PASSES):
        cleaned, unclosed = strip_raw_html_pass(text, strip_stray_closers=False)
        if unclosed:
            return cleaned, True
        if cleaned == text:
            cleaned, unclosed = strip_raw_html_pass(text, strip_stray_closers=True)
            if unclosed:
                return cleaned, True
            if cleaned == text:
                return text, False
        text = cleaned
    return (
        text.replace("<!--", "").replace("-->", "").replace("<", "").replace(">", ""),
        False,
    )


def sanitize_pass(s, strip_stray_closers=False):
    if "<" not in s and (not strip_stray_closers or "-->" not in s):
        return s

    bt_runs = {}
    bt_ptr = {}
    if "`" in s:
        for m in BACKTICK_RUN_RE.finditer(s):
            bt_runs.setdefault(m.end() - m.start(), []).append(m.start())
    cached_nl = s.find("\n") if bt_runs else -1
    last_gt = s.rfind(">")
    dead_k = set()
    cur_line_start = 0
    last_scan_pos = 0
    checked_line = -1
    token_re = TOKEN_WITH_CLOSE_RE if strip_stray_closers else TOKEN_NO_CLOSE_RE

    out = []
    i = 0
    n = len(s)
    while i < n:
        m = token_re.search(s, i)
        if m is None:
            out.append(s[i:])
            break
        pos = m.start()
        tok = m.group(0)

        # HTML block (CommonMark section 4.6 Types 1-7) or inline HTML / autolink
        if tok == "<":
            if pos < last_gt:
                am = AUTOLINK_RE.match(s, pos)
                if am is not None:
                    if pos > i:
                        out.append(s[i:pos])
                    out.append(am.group(1))
                    i = am.end()
                    continue

            # Advance cur_line_start monotonically across [last_scan_pos, pos).
            nl = s.rfind("\n", last_scan_pos, pos)
            if nl != -1:
                cur_line_start = nl + 1
            last_scan_pos = pos

            if checked_line != cur_line_start:
                checked_line = cur_line_start
                if cur_line_start >= i:
                    is_prefix, bq_depth = parse_container_prefix(s, cur_line_start, pos)
                    if is_prefix:
                        block_end = detect_html_block_end(s, pos, n, last_gt, bq_depth)
                        if block_end != -1:
                            if pos > i:
                                out.append(s[i:pos])
                            cleaned_block, unclosed = strip_raw_html(s[pos:block_end])
                            out.append(cleaned_block)
                            if unclosed:
                                break
                            i = block_end
                            continue

            if pos > i:
                out.append(s[i:pos])
            i, unclosed = consume_html_at(s, pos, n, last_gt, out, dead_k)
            if unclosed:
                break
            continue

        # Stray comment closers in prose (post-convergence pass only).
        # Matching -{2,} then checking the next char avoids quadratic regex
        # backtracking on long dash runs without a trailing '>'.
        if strip_stray_closers and tok[0] == "-":
            if pos > i:
                out.append(s[i:pos])
            end = m.end()
            if end < n and s[end] == ">":
                i = end + 1
            else:
                out.append(tok)
                i = end
            continue

        # Fenced code block candidate at line start (CommonMark section 4.5).
        if tok != "`":
            fence_ch = tok[-1]
            fence_end = m.end()
            lead = len(tok) - len(tok.lstrip(" "))
            j = pos + lead
            fence_len = fence_end - j
            line_end = s.find("\n", fence_end)
            info_end = n if line_end == -1 else line_end
            if fence_ch == "~" or "`" not in s[fence_end:info_end]:
                if pos > i:
                    out.append(s[i:pos])
                scan = n if line_end == -1 else line_end + 1
                while scan < n:
                    nl = s.find("\n", scan)
                    line_stop = n if nl == -1 else nl
                    next_line = n if nl == -1 else nl + 1
                    cj = scan
                    while cj < line_stop and cj - scan < 3 and s[cj] == " ":
                        cj += 1
                    cf_end = cj
                    while cf_end < line_stop and s[cf_end] == fence_ch:
                        cf_end += 1
                    scan = next_line
                    if (
                        cf_end - cj >= fence_len
                        and not s[cf_end:line_stop].strip(" \t")
                    ):
                        break
                out.append(s[pos:scan])
                i = scan
                continue
            # Invalid backtick fence (info string contains '`'): fall through
            # to single-line inline code-span handling at the first backtick.
            if j > i:
                out.append(s[i:j])
            pos = j
            run_end = fence_end
        else:
            if pos > i:
                out.append(s[i:pos])
            # Backslash-escaped opening backtick is literal in CommonMark.
            if pos > 0 and s[pos - 1] == "\\":
                bs = pos - 1
                while bs >= 0 and s[bs] == "\\":
                    bs -= 1
                if (pos - 1 - bs) % 2 == 1:
                    out.append("`")
                    i = pos + 1
                    continue
            run_end = pos + 1
            while run_end < n and s[run_end] == "`":
                run_end += 1

        # Closed single-line inline code span (exact-length backtick run on same line).
        k = run_end - pos
        runs = bt_runs.get(k)
        close_pos = -1
        if runs is not None:
            idx = bt_ptr.get(k, 0)
            n_runs = len(runs)
            while idx < n_runs and runs[idx] < run_end:
                idx += 1
            bt_ptr[k] = idx
            if idx < n_runs:
                cand = runs[idx]
                if cached_nl != -1 and cached_nl < run_end:
                    cached_nl = s.find("\n", run_end)
                if cached_nl == -1 or cand < cached_nl:
                    close_pos = cand
        if close_pos != -1:
            end = close_pos + k
            out.append(s[pos:end])
            i = end
        else:
            out.append(s[pos:run_end])
            i = run_end

    return "".join(out)


def sanitize_text(value):
    if not isinstance(value, str):
        return ""
    text = value[:MAX_SANITIZE_CHARS].replace("\r\n", "\n")
    # Strip invisible, bidi, and control characters globally first (including
    # inside code spans/fences, where they remain hidden to human reviewers).
    if NON_SAFE_RE.search(text) is not None:
        text = NON_SAFE_RE.sub(strip_invisible_chunk, text)
    for _ in range(MAX_SANITIZE_PASSES):
        cleaned = sanitize_pass(text, strip_stray_closers=False)
        if cleaned == text:
            cleaned = sanitize_pass(text, strip_stray_closers=True)
            if cleaned == text:
                return text
        text = cleaned
    return text.replace("<!--", "").replace("-->", "").replace("<", "").replace(">", "")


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
meta = None
if raw_path and os.path.isfile(raw_path):
    try:
        with open(raw_path, "r", encoding="utf-8") as fh:
            parsed = json.load(fh)
        if isinstance(parsed, dict):
            meta = parsed
    except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
        meta = None

if meta is None:
    if raw_path and os.path.isfile(raw_path):
        print(
            "::warning::PR metadata from gh pr view was invalid JSON; falling back to event payload fields."
        )
    ev_pr = load_event_pr()
    author_login = event_author_login(ev_pr)
    out = {
        "title": sanitize_text(ev_pr.get("title", "")),
        "body": sanitize_text(ev_pr.get("body", "")),
        "author": {"login": sanitize_text(author_login)},
        "changedFiles": None,
        "additions": None,
        "deletions": None,
    }
else:
    author = meta.get("author")
    if isinstance(author, dict) and isinstance(author.get("login"), str):
        author_login = author.get("login", "")
    else:
        author_login = event_author_login(load_event_pr())
    out = {
        "title": sanitize_text(meta.get("title", "")),
        "body": sanitize_text(meta.get("body", "")),
        "author": {"login": sanitize_text(author_login)},
        "changedFiles": meta.get("changedFiles"),
        "additions": meta.get("additions"),
        "deletions": meta.get("deletions"),
    }

with open(dest_path, "w", encoding="utf-8") as fh:
    json.dump(out, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
PY
