"""Shared static-contract helpers for GitHub Actions workflow test suites.

Provides tokenization and flag/tool extraction for ``claude_args``, extraction
of ``anthropics/claude-code-action`` steps with ``CLAUDE_HARDENED_ARGS``
expansion, and a minimal GitHub Actions ``if:`` expression parser/evaluator.
"""

from __future__ import annotations

from collections.abc import Iterable, Mapping, Sequence
import math
import re
import shlex
from typing import Any

__all__ = [
    "ExprError",
    "claude_code_action_steps",
    "claude_tokens",
    "evaluate",
    "flag_values",
    "tokenize",
    "tool_list",
]

_ACTIONS_EXPR_RE = re.compile(r"\$\{\{.*?\}\}", re.DOTALL)
_HARDENED_ARGS_RE = re.compile(r"\$\{\{\s*env\.CLAUDE_HARDENED_ARGS\s*\}\}")
_CLAUDE_ACTION_PREFIX = "anthropics/claude-code-action@"

_TOKEN_RE = re.compile(
    r"\s*(?:(&&|\|\||==|!=|!|\(|\)|,)|'((?:[^']|'')*)'|([A-Za-z_][A-Za-z0-9_.\-]*))"
)
_STATUS_FUNCS = frozenset({"success", "failure", "cancelled", "always"})


def claude_tokens(raw: str) -> list[str]:
    """Tokenize a ``claude_args`` string using shell-quote semantics.

    Strips ``#`` comment lines and replaces ``${{ ... }}`` expressions with an
    inert placeholder before calling ``shlex.split`` so shell metacharacters in
    quoted tool specs (e.g. ``Bash(gh pr comment:*)``, ``Read(.git/**)``) stay
    intact.
    """
    uncommented = "\n".join(
        line for line in raw.split("\n") if not line.strip().startswith("#")
    )
    substituted = _ACTIONS_EXPR_RE.sub("EXPR", uncommented)
    return shlex.split(substituted)


def flag_values(toks: Sequence[str]) -> dict[str, list[str]]:
    """Group ``--flag`` tokens with their value tokens, including ``--flag=value``.

    Stops flag parsing at a bare ``--`` end-of-options marker.
    """
    flags: dict[str, list[str]] = {}
    cur: str | None = None
    for tok in toks:
        if tok == "--":
            break
        if tok.startswith("--"):
            name, eq, val = tok[2:].partition("=")
            if not name:
                cur = None
                continue
            flags.setdefault(name, [])
            if eq:
                flags[name].append(val)
                cur = None
            else:
                cur = name
        elif cur is not None:
            flags[cur].append(tok)
    return flags


def tool_list(values: Iterable[str]) -> list[str]:
    """Split comma-separated tool specs while preserving parenthesized patterns."""
    if isinstance(values, (str, bytes)):
        raise TypeError(
            "tool_list expects an iterable of strings, not a bare str/bytes"
        )
    items: list[str] = []
    for raw in values:
        depth = 0
        start = 0
        for idx, ch in enumerate(raw):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth = max(0, depth - 1)
            elif ch == "," and depth == 0:
                item = raw[start:idx].strip()
                if item:
                    items.append(item)
                start = idx + 1
        tail = raw[start:].strip()
        if tail:
            items.append(tail)
    return items


def claude_code_action_steps(
    wf: Mapping[str, Any],
) -> list[tuple[str | None, dict[str, Any], str]]:
    """Find every ``anthropics/claude-code-action@`` step across ``wf['jobs']``.

    Expands ``${{ env.CLAUDE_HARDENED_ARGS }}`` from the enclosing step, job,
    or workflow ``env`` into ``with.claude_args`` and returns
    ``(step_id, step_dict, expanded_claude_args)`` in workflow order.
    """
    wf_env = wf.get("env") if isinstance(wf.get("env"), Mapping) else {}
    wf_block = wf_env.get("CLAUDE_HARDENED_ARGS", "")
    jobs = wf.get("jobs")
    if not isinstance(jobs, Mapping):
        return []

    found: list[tuple[str | None, dict[str, Any], str]] = []
    for job in jobs.values():
        if not isinstance(job, Mapping):
            continue
        job_env = job.get("env") if isinstance(job.get("env"), Mapping) else {}
        job_block = job_env.get("CLAUDE_HARDENED_ARGS", wf_block)
        steps = job.get("steps")
        if not isinstance(steps, list):
            continue
        for step in steps:
            if not isinstance(step, dict):
                continue
            if not str(step.get("uses", "")).startswith(_CLAUDE_ACTION_PREFIX):
                continue
            step_env = step.get("env") if isinstance(step.get("env"), Mapping) else {}
            block_val = step_env.get("CLAUDE_HARDENED_ARGS", job_block)
            block = "" if block_val is None else str(block_val)
            step_with = (
                step.get("with") if isinstance(step.get("with"), Mapping) else {}
            )
            raw_args = step_with.get("claude_args")
            args_str = "" if raw_args is None else str(raw_args)
            expanded = _HARDENED_ARGS_RE.sub(lambda _m, b=block: b, args_str)
            step_id = step.get("id")
            found.append((None if step_id is None else str(step_id), step, expanded))
    return found


class ExprError(Exception):
    """Raised when a GitHub Actions ``if:`` expression cannot be parsed or evaluated."""


def tokenize(expr: str) -> list[tuple[str, str]]:
    """Tokenize a GitHub Actions expression into ``(kind, value)`` pairs."""
    toks: list[tuple[str, str]] = []
    src = expr.strip()
    i = 0
    while i < len(src):
        match = _TOKEN_RE.match(src, i)
        if not match or match.end() == i:
            raise ExprError(f"cannot tokenize at {src[i:]!r}")
        op, string, ident = match.groups()
        if op is not None:
            toks.append(("op", op))
        elif string is not None:
            toks.append(("str", string.replace("''", "'")))
        else:
            toks.append(("id", ident))
        i = match.end()
        while i < len(src) and src[i].isspace():
            i += 1
    return toks


def _resolve_status(name: str, env: Mapping[str, Any]) -> bool:
    key_with_parens = f"{name}()"
    if key_with_parens in env:
        return bool(env[key_with_parens])
    if name in env:
        return bool(env[name])
    if name == "always":
        return True
    if name == "cancelled":
        return False
    cancelled = _resolve_status("cancelled", env)
    failed = bool(env.get("_failed", env.get("failure()", env.get("failure", False))))
    if name == "failure":
        return failed and not cancelled
    if name == "success":
        return not failed and not cancelled
    raise ExprError(f"unsupported function {name}()")


def _is_supported_context(parts: list[str]) -> bool:
    if not all(parts):
        return False
    if (
        len(parts) == 3
        and parts[0] == "steps"
        and parts[2] in ("outcome", "conclusion")
    ):
        return True
    if len(parts) == 4 and parts[0] == "steps" and parts[2] == "outputs":
        return True
    if len(parts) == 3 and parts[0] == "needs" and parts[2] == "result":
        return True
    if len(parts) == 4 and parts[0] == "needs" and parts[2] == "outputs":
        return True
    if len(parts) == 2 and parts[0] == "inputs":
        return True
    return False


def _lookup_context(ident: str, env: Mapping[str, Any]) -> Any:
    parts = ident.split(".")
    if not _is_supported_context(parts):
        raise ExprError(f"unsupported context {ident}")
    if ident in env:
        return env[ident]
    cur: Any = env
    for part in parts:
        if isinstance(cur, Mapping) and part in cur:
            cur = cur[part]
        else:
            return None
    return cur


def _to_actions_number(val: Any) -> float | None:
    if val is None:
        return 0.0
    if isinstance(val, bool):
        return 1.0 if val else 0.0
    if isinstance(val, (int, float)):
        num = float(val)
        return num if math.isfinite(num) else None
    if isinstance(val, str):
        stripped = val.strip()
        if not stripped:
            return 0.0
        if "_" in stripped:
            return None
        try:
            num = float(stripped)
        except ValueError:
            return None
        return num if math.isfinite(num) else None
    return None


def _actions_eq(left: Any, right: Any) -> bool:
    if isinstance(left, str) and isinstance(right, str):
        return left.lower() == right.lower()
    if isinstance(left, bool) and isinstance(right, bool):
        return left is right
    if left is None and right is None:
        return True
    if (
        isinstance(left, (int, float))
        and not isinstance(left, bool)
        and isinstance(right, (int, float))
        and not isinstance(right, bool)
    ):
        return left == right
    if type(left) is type(right):
        return left is right
    a = _to_actions_number(left)
    b = _to_actions_number(right)
    return a is not None and b is not None and a == b


class _ExprParser:
    def __init__(self, toks: list[tuple[str, str]], ctx: Mapping[str, Any]) -> None:
        self._toks = toks
        self._ctx = ctx
        self._pos = 0

    def parse(self) -> bool:
        result = self._disj()
        if self._pos != len(self._toks):
            raise ExprError(f"trailing tokens {self._toks[self._pos :]!r}")
        return bool(result)

    def _peek(self) -> tuple[str | None, str | None]:
        return self._toks[self._pos] if self._pos < len(self._toks) else (None, None)

    def _take(self, kind: str | None = None, val: str | None = None) -> tuple[str, str]:
        tok_kind, tok_val = self._peek()
        if (
            tok_kind is None
            or tok_val is None
            or (kind is not None and tok_kind != kind)
            or (val is not None and tok_val != val)
        ):
            raise ExprError(f"expected {kind} {val}, got {(tok_kind, tok_val)!r}")
        self._pos += 1
        return (tok_kind, tok_val)

    def _primary(self) -> Any:
        kind, val = self._peek()
        if (kind, val) == ("op", "("):
            self._take()
            inner = self._disj()
            self._take("op", ")")
            return inner
        if kind == "str":
            self._take()
            return val
        if kind == "id" and val is not None:
            self._take()
            low = val.lower()
            if low in ("true", "false"):
                return low == "true"
            if low == "null":
                return None
            if self._peek() == ("op", "("):
                self._take()
                if low not in _STATUS_FUNCS:
                    raise ExprError(f"unsupported function {val}()")
                self._take("op", ")")
                return _resolve_status(low, self._ctx)
            return _lookup_context(val, self._ctx)
        raise ExprError(f"unexpected token {(kind, val)!r}")

    def _unary(self) -> Any:
        if self._peek() == ("op", "!"):
            self._take()
            return not self._unary()
        return self._primary()

    def _cmp(self) -> Any:
        left = self._unary()
        while self._peek() in (("op", "=="), ("op", "!=")):
            op = self._take()[1]
            right = self._unary()
            left = _actions_eq(left, right) == (op == "==")
        return left

    def _conj(self) -> Any:
        left = self._cmp()
        while self._peek() == ("op", "&&"):
            self._take()
            right = self._cmp()
            left = left and right
        return left

    def _disj(self) -> Any:
        left = self._conj()
        while self._peek() == ("op", "||"):
            self._take()
            right = self._conj()
            left = left or right
        return left


def evaluate(expr: str, env: Mapping[str, Any] | None = None) -> bool:
    """Evaluate a GitHub Actions ``if:`` expression against ``env``.

    Supports ``!``, ``&&``, ``||``, ``( )``, ``==``, ``!=``, string/bool/null
    literals, status functions (``success()``, ``failure()``, ``cancelled()``,
    ``always()``), and dotted lookups for ``steps.<id>.outcome|conclusion``,
    ``steps.<id>.outputs.<key>``, ``needs.<job>.result``,
    ``needs.<job>.outputs.<key>``, and ``inputs.<key>`` (either flat dotted
    keys or nested dicts in ``env``; missing keys evaluate to ``None``).
    Equality follows GitHub Actions semantics (case-insensitive strings,
    numeric cross-type coercion for ``null``/booleans/strings/numbers), and a
    condition naming no status function is implicitly wrapped in
    ``success() && (...)``.
    """
    ctx: Mapping[str, Any] = {} if env is None else env
    src = expr.strip()
    if src.startswith("${{") and src.endswith("}}"):
        src = src[3:-2]
    toks = tokenize(src)
    if not toks:
        raise ExprError("empty expression")

    has_status_func = any(
        toks[idx][0] == "id"
        and toks[idx][1].lower() in _STATUS_FUNCS
        and idx + 1 < len(toks)
        and toks[idx + 1] == ("op", "(")
        for idx in range(len(toks))
    )
    if not has_status_func:
        toks = (
            [("id", "success"), ("op", "("), ("op", ")"), ("op", "&&"), ("op", "(")]
            + toks
            + [("op", ")")]
        )
    return _ExprParser(toks, ctx).parse()
