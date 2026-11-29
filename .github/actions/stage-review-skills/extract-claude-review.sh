#!/usr/bin/env bash
# Validate and extract Claude's final review text from claude-code-action's
# execution_file (a JSON array of SDK messages), apply defensive redaction, and
# enforce character and UTF-8 byte limits before writing DEST.
#
# Delegates refusal and result-envelope classification to the sibling
# classify-claude-failure.sh helper so classification semantics stay single-source.
#
# Env:
#   EXEC_FILE            — path to execution_file (required)
#   DEST                 — output path for final review text (required; overwritten)
#   REDACT_ANTHROPIC_KEY — optional exact secret to redact if non-empty
#   REDACT_GITHUB_TOKEN  — optional exact secret to redact if non-empty
#   MAX_CHARS            — optional max character count (default 65536)
#   MAX_BYTES            — optional max UTF-8 byte count (default 120000)
#
# Exit status:
#   0        — validated, redacted, size-bounded review written to DEST.
#   non-zero — execution_file missing/malformed, non-success/refusal result,
#              empty review text, invalid size bounds, or write failure.
#
# Security: never echoes untrusted execution_file content to stdout or stderr.
set -euo pipefail

EXEC_FILE="${EXEC_FILE:-}"
DEST="${DEST:?DEST is required}"

# Clear any stale output first so a failed run never leaves an old review behind.
rm -f -- "$DEST"

if ! command -v python3 >/dev/null 2>&1; then
  echo "extract-claude-review: python3 is required" >&2
  exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CLASSIFIER="$SCRIPT_DIR/classify-claude-failure.sh"
if [[ ! -f "$CLASSIFIER" || ! -r "$CLASSIFIER" ]]; then
  echo "extract-claude-review: classify-claude-failure.sh is missing or unreadable" >&2
  exit 1
fi

if [[ -z "$EXEC_FILE" || ! -f "$EXEC_FILE" || ! -r "$EXEC_FILE" ]]; then
  echo "extract-claude-review: execution_file is missing or unreadable" >&2
  exit 1
fi

class_tmp="$(mktemp)"
trap 'rm -f -- "${class_tmp:-}"' EXIT

if ! TRACE="$EXEC_FILE" DEST="$class_tmp" bash "$CLASSIFIER"; then
  echo "extract-claude-review: classify-claude-failure.sh failed" >&2
  exit 1
fi

verdict="$(sed -n 's/^verdict=//p' "$class_tmp" | head -n 1)"
result_subtype="$(sed -n 's/^result_subtype=//p' "$class_tmp" | head -n 1)"

if [[ "$verdict" == "refused" ]]; then
  echo "extract-claude-review: Claude execution ended in a refusal (subtype=${result_subtype:-unrecognized})" >&2
  exit 1
fi

if [[ "$verdict" != "not_refused" || "$result_subtype" != "success" ]]; then
  echo "extract-claude-review: Claude execution did not succeed (verdict=${verdict:-unknown}, subtype=${result_subtype:-unrecognized})" >&2
  exit 1
fi

EXEC_FILE="$EXEC_FILE" \
DEST="$DEST" \
REDACT_ANTHROPIC_KEY="${REDACT_ANTHROPIC_KEY:-}" \
REDACT_GITHUB_TOKEN="${REDACT_GITHUB_TOKEN:-}" \
MAX_CHARS="${MAX_CHARS:-65536}" \
MAX_BYTES="${MAX_BYTES:-120000}" \
python3 -I - <<'PY'
import bisect
import json
import os
import re
import sys

NOTICE = "\n\n---\n*Review truncated to fit the GitHub PR review size limit.*"
_TOKEN_SPECS = (
    (r"sk-ant-[A-Za-z0-9_-]{20,}", False),
    (r"gh[pousr]_[A-Za-z0-9_]{36,251}", True),
    (r"github_pat_[A-Za-z0-9_]{11,221}", True),
)
TOKEN_PATTERNS = tuple(
    re.compile(rf"\b{pat}\b" if wb else pat, re.ASCII)
    for pat, wb in _TOKEN_SPECS
)
CROSS_BLOCK_TOKEN_PATTERNS = tuple(
    (re.compile(pat, re.ASCII), wb)
    for pat, wb in _TOKEN_SPECS
)


def is_ascii_word(ch):
    return ch.isascii() and (ch.isalnum() or ch == "_")


def fail(msg):
    print(f"extract-claude-review: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_positive_int(name, default):
    raw = os.environ.get(name, "")
    if raw == "":
        return default
    try:
        val = int(raw, 10)
    except ValueError:
        fail(f"{name} must be an integer")
    if val < 1:
        fail(f"{name} must be positive")
    return val


def is_main_assistant(entry):
    return entry.get("type") == "assistant" and entry.get("parent_tool_use_id") is None


exec_file = os.environ.get("EXEC_FILE", "")
dest = os.environ.get("DEST", "")
if not exec_file or not dest:
    fail("EXEC_FILE and DEST are required")

max_chars = parse_positive_int("MAX_CHARS", 65536)
max_bytes = parse_positive_int("MAX_BYTES", 120000)

notice_chars = len(NOTICE)
notice_bytes = len(NOTICE.encode("utf-8"))
if max_chars < notice_chars or max_bytes < notice_bytes:
    fail("MAX_CHARS and MAX_BYTES must be at least the truncation notice length")

try:
    with open(exec_file, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
    fail("execution_file is unreadable or not valid JSON")

if not isinstance(data, list):
    fail("execution_file is not a JSON array")

entries = [entry for entry in data if isinstance(entry, dict)]

result_idx = None
for idx, entry in enumerate(entries):
    if entry.get("type") == "result":
        result_idx = idx

if result_idx is None:
    fail("execution_file contains no result entry")

result = entries[result_idx]
before = entries[:result_idx]

# Belt-and-suspenders guard (classify-claude-failure.sh already enforces both).
if result.get("is_error") is not False or result.get("subtype") != "success":
    fail("Claude execution did not succeed")

def normalize_utf8(text):
    # Normalize lone surrogates from JSON escapes so UTF-8 encoding and offsets align.
    return text.encode("utf-8", errors="replace").decode("utf-8")


parts = None
body = ""
res_text = result.get("result")
if isinstance(res_text, str) and res_text.strip():
    body = normalize_utf8(res_text)
else:
    for entry in reversed(before):
        if not is_main_assistant(entry):
            continue
        msg = entry.get("message")
        if isinstance(msg, dict):
            content = msg.get("content")
            if isinstance(content, str):
                body = normalize_utf8(content)
            elif isinstance(content, list):
                parts = [
                    normalize_utf8(block["text"])
                    for block in content
                    if isinstance(block, dict)
                    and block.get("type") == "text"
                    and isinstance(block.get("text"), str)
                ]
                body = "\n".join(parts)
        break

if not body.strip():
    fail("Claude execution produced empty review text")

env_secrets = [
    val
    for secret_var in ("REDACT_ANTHROPIC_KEY", "REDACT_GITHUB_TOKEN")
    if (val := os.environ.get(secret_var, ""))
]

# Fail-closed split live secret check: redact intact verbatim secrets on a
# temporary copy first, then reject any secret surviving via whitespace/newlines.
tmp = body
for secret_val in env_secrets:
    tmp = tmp.replace(secret_val, "[REDACTED]")
compact = "".join(tmp.split())
for secret_val in env_secrets:
    compact_sec = "".join(secret_val.split())
    if len(compact_sec) >= 8 and compact_sec in compact:
        fail("extracted review appears to contain a split secret")

# Cross-block TOKEN_PATTERNS redaction when fallback joined multiple text blocks.
if parts is not None and len(parts) > 1:
    raw_joined = "".join(parts)
    starts = []
    pos = 0
    for part in parts:
        starts.append(pos)
        pos += len(part)

    spans = []
    for pattern, needs_wb in CROSS_BLOCK_TOKEN_PATTERNS:
        cursor = 0
        while cursor < len(raw_joined):
            match = pattern.search(raw_joined, cursor)
            if match is None:
                break
            s, e = match.span()
            if e <= s:
                cursor = s + 1
                continue
            b_start = bisect.bisect_right(starts, s) - 1
            b_end = bisect.bisect_right(starts, e - 1) - 1
            if b_start == b_end:
                cursor = s + 1
                continue
            s_b = s + b_start
            e_b = e + b_end
            if needs_wb and s_b > 0 and is_ascii_word(body[s_b - 1]):
                cursor = s + 1
                continue
            if needs_wb and e_b < len(body) and is_ascii_word(body[e_b]):
                matched_end = None
                b = b_end
                while b > b_start:
                    cand_e = starts[b]
                    if cand_e <= s:
                        break
                    if pattern.fullmatch(raw_joined, s, cand_e):
                        cand_b_end = bisect.bisect_right(starts, cand_e - 1) - 1
                        if cand_b_end > b_start:
                            matched_end = (cand_e, cand_e + cand_b_end)
                        break
                    b = bisect.bisect_left(starts, cand_e) - 1
                if matched_end is None:
                    cursor = s + 1
                    continue
                e, e_b = matched_end
            spans.append((s_b, e_b))
            cursor = e

    if spans:
        spans.sort()
        merged = [spans[0]]
        for s_b, e_b in spans[1:]:
            prev_s, prev_e = merged[-1]
            if s_b <= prev_e:
                merged[-1] = (prev_s, max(prev_e, e_b))
            else:
                merged.append((s_b, e_b))
        chunks = []
        cursor = 0
        for s_b, e_b in merged:
            chunks.append(body[cursor:s_b])
            chunks.append("[REDACTED]")
            cursor = e_b
        chunks.append(body[cursor:])
        body = "".join(chunks)

# Defensive redaction BEFORE truncation so secrets cannot split across cuts.
for secret_val in env_secrets:
    body = body.replace(secret_val, "[REDACTED]")

for pattern in TOKEN_PATTERNS:
    body = pattern.sub("[REDACTED]", body)

body = body.strip()
if not body:
    fail("Claude execution produced empty review text")

# Enforce both character and UTF-8 byte ceilings on clean character boundaries.
if len(body) > max_chars or len(body.encode("utf-8")) > max_bytes:
    prefix = body[: max_chars - notice_chars]
    max_prefix_bytes = max_bytes - notice_bytes
    prefix_bytes = prefix.encode("utf-8")
    if len(prefix_bytes) > max_prefix_bytes:
        prefix = prefix_bytes[:max_prefix_bytes].decode("utf-8", errors="ignore")
    body = prefix + NOTICE

if len(body) > max_chars or len(body.encode("utf-8")) > max_bytes:
    fail("truncated review exceeds configured size limits")

try:
    with open(dest, "w", encoding="utf-8") as fh:
        fh.write(body)
except OSError:
    try:
        os.unlink(dest)
    except OSError:
        pass
    fail("failed to write destination file")
PY
