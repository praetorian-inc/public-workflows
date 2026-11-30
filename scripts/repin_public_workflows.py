#!/usr/bin/env python3
"""Plan or apply one grouped public-workflows pin update per repository.

Stdlib only. Importing this module does not touch the network. Caller
repositories are never checked out; reads and writes go through ``gh`` and
``GH_TOKEN``. The token is not placed on a command line, in git config, or in
printed errors.

Library discovery: git and ``gh`` already do transport and ancestry. Exact
``vX.Y.Z`` comparison is a three-integer tuple. Pin and Dependabot edits are
surgical text edits so comments, quotes, and unrelated YAML stay put; a YAML
library would reformat the file and a new dependency is out of scope.

CLI (the tag workflow calls this; flags override the matching env var):

    python3 scripts/repin_public_workflows.py \\
        --tag "$REPIN_TAG" \\
        --source-root "$REPIN_SOURCE_ROOT" \\
        [--org praetorian-inc] \\
        [--dry-run] \\
        [--allow-major-bump] \\
        [--strict] \\
        [--only repo-a,repo-b] \\
        [--bot-login praetorian-ci-repin[bot]]

    --tag / REPIN_TAG
        Annotated tag to peel. Stable ``vX.Y.Z`` only.
    --source-root / REPIN_SOURCE_ROOT
        This public-workflows checkout. Used to peel the tag, compare ancestry,
        and ``git diff --name-only`` of ``.github/workflows``.
    --org
        GitHub organization. Default ``praetorian-inc``.
    --dry-run / REPIN_DRY_RUN
        ``true`` prints the plan and does not create refs, commits, or pull
        requests. Default is apply.
    --allow-major-bump / REPIN_ALLOW_MAJOR
        ``true`` allows a major bump versus the previous stable annotated tag.
    --strict / REPIN_STRICT
        ``true`` makes an invalid tag an error (exit 1) instead of a skip.
        Prerelease, lightweight, and disallowed major bumps still skip (exit 0).
    --only
        Comma-separated repository names. Limits which repositories are opened.
    --bot-login / REPIN_BOT_LOGIN
        Login compared to commit author logins. Default
        ``praetorian-ci-repin[bot]``.

When ``GITHUB_STEP_SUMMARY`` is set, the markdown summary is appended to that
file. One line per repository is printed. Exit 1 if any repository failed.
Exit 0 when the tag is skipped. A missing ``--tag`` or ``--source-root`` is
exit 1.

The only ref written is ``refs/heads/chore/repin-public-workflows``. The
default branch is never pushed. This program does not call a pull-request
merge API and does not enable automatic merging.

Pull request title, body, and commit message list reusable workflow filenames
and the peeled SHA only, plus this marker so a later run can see a close:

    <!-- repin-public-workflows version=vX.Y.Z sha=<40-hex> -->

That text, plus the branch name, is refused only when it would be published
on a public repository and it contains a Linear id or a private repository
name. Private and internal repositories are not refused. The source
repository name ``public-workflows`` is not a private name. A Dependabot
close comment that would still violate that rule is not posted; the pin
pull request still succeeds.

Workflow contract (apply in ``.github/workflows`` if this file is not edited
here):

- ``linear-id-required.yml`` ``exempt-authors`` default must be
  ``dependabot[bot] praetorian-ci-repin[bot]``. The assertion in
  ``test/linear-id-required.test.sh`` must expect that default. Add a
  behavioral case that ``praetorian-ci-repin[bot]`` passes with no issue id
  when the step uses that default (no seventh-arg override).
- ``version-check.yml`` must exit 0 before the plugin.json comparison when
  every path from ``git diff --name-only origin/main...HEAD`` is under
  ``.github/workflows/``, or is exactly ``.github/dependabot.yml`` or
  ``.github/repin-public-workflows.yml``. Any other path keeps today's check.
  An empty diff is not an exemption.
- A non-callable workflow (no ``workflow_call``) runs from the default
  branch after Auto Tag succeeds (``workflow_run`` on that workflow's
  ``completed`` event), and on ``workflow_dispatch``. A raw tag push does not
  run it. Job permissions stay ``contents: read``
  (the workflow ``GITHUB_TOKEN`` is not the app token). It reads repository
  secrets ``REPIN_APP_ID`` and ``REPIN_APP_PRIVATE_KEY`` only — do not create
  organization secrets of these names. It mints a GitHub App token with
  ``actions/create-github-app-token`` limited to ``permission-contents: write``,
  ``permission-pull-requests: write``, and ``permission-workflows: write``,
  and does not set an empty ``repositories`` list. It checks out this
  repository with ``persist-credentials: false`` and ``fetch-depth: 0``, and
  does not pass the app token into checkout or into a reusable workflow.
  ``GH_TOKEN`` for the program step is the app token output. The Auto Tag path
  finds the annotated stable tag on the Auto Tag commit and calls the program
  with that tag and strict false. It does not use ``github.ref_name``.
  ``workflow_dispatch`` passes the input tag, ``--strict``, and the dispatch
  dry-run / allow-major flags. App slug: ``praetorian-ci-repin``. Do not
  enable automatic merging. Do not bypass rulesets on default branches.
- ``self-audit.yml`` must run ``python3 test/repin_public_workflows_test.py``
  and include that path in its pull_request and push path filters.
- README must document ``.github/repin-public-workflows.yml`` (``opt_out: true``
  freezes every pin; ``freeze:`` lists reusable workflow filenames; other
  ``opt_out`` values fail that repository), the hard exclusions
  (leaderboard-metrics.yml, leaderboard-backfill.yml, pull_request
  version-bump callers, ts-ci.yml with ``enable-private-deps: true`` and a
  blank ``private-deps-repos``), repository exclusions (archived, forks,
  templates, sandbox names, this repository), the repository-secret boundary,
  the app slug, no automatic merging, and no default-branch ruleset bypass.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from urllib.parse import quote, urlencode

DEFAULT_BOT = "praetorian-ci-repin[bot]"
REPIN_BRANCH = "chore/repin-public-workflows"
REPIN_REF = "refs/heads/chore/repin-public-workflows"
OIDC_WORKFLOWS = frozenset({"leaderboard-metrics.yml", "leaderboard-backfill.yml"})
_STABLE_TAG = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
_PRERELEASE_TAG = re.compile(r"^v\d+\.\d+\.\d+-")
_VERSION_TOKEN = re.compile(r"^v[0-9A-Za-z][0-9A-Za-z.+_-]*\.[0-9A-Za-z.+_-]*$")
_LINEAR_ID = re.compile(r"\b[A-Z][A-Z0-9]+-\d+\b")
_PIN_RE = re.compile(
    r"^(?P<prefix>[ \t]*(?:-[ \t]*)?uses:[ \t]*)"
    r"(?P<quote>['\"]?)"
    r"(?P<owner>[A-Za-z0-9_.-]+)/(?P<repo>[A-Za-z0-9_.-]+)/"
    r"\.github/workflows/(?P<file>[^/@'\"\s]+\.ya?ml)"
    r"@(?P<sha>[0-9a-fA-F]{40})"
    r"(?P<endquote>['\"]?)"
    r"(?P<rest>.*)$"
)
_MARKER_RE = re.compile(
    r"<!--\s*repin-public-workflows\s+version=(v\d+\.\d+\.\d+)\s+sha=([0-9a-f]{40})\s*-->"
)
CLOSE_COMMENT = (
    "Closing this pull request. Reusable workflow pins are updated on "
    "chore/repin-public-workflows."
)


class TagSkip(Exception):
    """The tag is recognized and intentionally not acted on."""


class TagError(Exception):
    """A strict invocation named a tag this program will not accept."""


class OptOutError(Exception):
    """``.github/repin-public-workflows.yml`` has an opt_out value other than true/false."""


class RefusedRef(Exception):
    """A ref other than the grouped repin branch, including the default branch."""


class GitHubError(Exception):
    """A non-success response from ``gh api``."""

    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status = int(status)
        self.message = message


@dataclass(frozen=True, order=True)
class Version:
    major: int
    minor: int
    patch: int

    @classmethod
    def parse(cls, tag: str) -> Version | None:
        match = _STABLE_TAG.fullmatch(tag)
        if not match:
            return None
        return cls(int(match.group(1)), int(match.group(2)), int(match.group(3)))

    def __str__(self) -> str:
        return f"v{self.major}.{self.minor}.{self.patch}"


@dataclass(frozen=True)
class Release:
    tag: str
    version: Version
    sha: str


@dataclass(frozen=True)
class OptOut:
    freeze_all: bool
    freeze: frozenset[str]


@dataclass(frozen=True)
class RewriteResult:
    text: str
    updated: tuple[str, ...]
    skipped: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class RepoResult:
    repo: str
    status: str
    detail: str
    public: bool = True


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _code_line(line: str) -> str:
    """Drop a full-line or unquoted trailing comment. Keep quoted hashes."""
    if line.lstrip().startswith("#"):
        return ""
    out: list[str] = []
    quote_char = ""
    for char in line:
        if quote_char:
            out.append(char)
            if char == quote_char:
                quote_char = ""
            continue
        if char in {"'", '"'}:
            quote_char = char
            out.append(char)
            continue
        if char == "#":
            break
        out.append(char)
    return "".join(out).rstrip()


def _unquote(value: str) -> str:
    text = value.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in {"'", '"'}:
        return text[1:-1]
    return text


def _scalar(value: str) -> str:
    text = value.strip()
    if not text:
        return ""
    if text[0] in {"'", '"'}:
        end = text.find(text[0], 1)
        if end > 0:
            return text[1:end]
    return text.split()[0]


def _is_true(value: str) -> bool:
    return _scalar(value) == "true"


def _is_blank(value: str | None) -> bool:
    if value is None:
        return True
    return _scalar(value).strip() == ""


def _git(source_root: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", source_root, *args],
        capture_output=True,
        text=True,
        check=False,
    )


def _tag_type(source_root: str, tag: str) -> str | None:
    proc = _git(source_root, "cat-file", "-t", f"refs/tags/{tag}")
    if proc.returncode != 0:
        return None
    return proc.stdout.strip()


def _peel(source_root: str, tag: str) -> str:
    proc = _git(source_root, "rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}")
    if proc.returncode != 0:
        raise TagError(f"cannot peel {tag}")
    return proc.stdout.strip().lower()


def previous_stable_version(source_root: str, version: Version) -> Version | None:
    proc = _git(
        source_root,
        "for-each-ref",
        "--format=%(objecttype) %(refname:short)",
        "refs/tags",
    )
    best: Version | None = None
    for line in proc.stdout.splitlines():
        kind, _, name = line.partition(" ")
        if kind != "tag":
            continue
        parsed = Version.parse(name)
        if parsed is not None and parsed < version and (best is None or parsed > best):
            best = parsed
    return best


def _branch_tip(source_root: str, branch: str) -> str | None:
    for ref in (f"refs/heads/{branch}", f"refs/remotes/origin/{branch}"):
        proc = _git(source_root, "rev-parse", "--verify", ref)
        if proc.returncode == 0:
            return proc.stdout.strip().lower()
    return None


def _on_default_branch(source_root: str, sha: str, branch: str) -> bool:
    tip = _branch_tip(source_root, branch)
    if tip is None:
        return False
    return sha == tip or _is_ancestor(source_root, sha, tip)


def classify_release(
    source_root: str,
    tag: str,
    *,
    allow_major: bool,
    strict: bool,
    default_branch: str = "main",
) -> Release:
    name = tag.strip()
    if name.startswith("refs/tags/"):
        name = name[len("refs/tags/") :]
    if _PRERELEASE_TAG.match(name):
        raise TagSkip(f"prerelease tag {name}")
    parsed = Version.parse(name)
    if parsed is None:
        message = f"invalid tag {name}"
        raise TagError(message) if strict else TagSkip(message)
    kind = _tag_type(source_root, name)
    if kind is None:
        message = f"tag {name} not found"
        raise TagError(message) if strict else TagSkip(message)
    if kind != "tag":
        raise TagSkip(f"lightweight tag {name}")
    sha = _peel(source_root, name)
    if not _on_default_branch(source_root, sha, default_branch):
        message = f"tag {name} is not contained in {default_branch}"
        raise TagError(message) if strict else TagSkip(message)
    previous = previous_stable_version(source_root, parsed)
    if previous is not None and parsed.major > previous.major and not allow_major:
        raise TagSkip(f"major bump {previous} -> {parsed}")
    return Release(tag=name, version=parsed, sha=sha)


def _commit_exists(source_root: str, sha: str) -> bool:
    proc = _git(source_root, "cat-file", "-e", f"{sha}^{{commit}}")
    return proc.returncode == 0


def _is_ancestor(source_root: str, ancestor: str, descendant: str) -> bool:
    proc = _git(source_root, "merge-base", "--is-ancestor", ancestor, descendant)
    return proc.returncode == 0


def commit_relation(source_root: str, pin_sha: str, target_sha: str) -> str:
    pin = pin_sha.lower()
    target = target_sha.lower()
    if pin == target:
        return "same"
    if not _commit_exists(source_root, pin):
        return "missing"
    if _is_ancestor(source_root, pin, target):
        return "ancestor"
    if _is_ancestor(source_root, target, pin):
        return "descendant"
    return "diverged"


_LOCAL_WORKFLOW_USES = re.compile(
    r"uses:\s*['\"]?(?:\./)?(\.github/workflows/[^\s'\"#@]+\.ya?ml)"
)
_LOCAL_ACTION_PATH = re.compile(r"(?:_pw/)?(\.github/actions/[A-Za-z0-9_./-]+)")


def _show_file(source_root: str, sha: str, path: str) -> str | None:
    proc = _git(source_root, "show", f"{sha}:{path}")
    if proc.returncode != 0:
        return None
    return proc.stdout


def _paths_changed(source_root: str, pin_sha: str, target_sha: str, paths: list[str]) -> bool:
    if not paths:
        return False
    proc = _git(source_root, "diff", "--name-only", pin_sha, target_sha, "--", *paths)
    if proc.returncode != 0:
        return False
    return bool(proc.stdout.strip())


def _action_directory(path: str) -> str:
    """A file under ``.github/actions/<name>/`` stands for that whole action."""
    parts = path.split("/")
    if len(parts) >= 3 and parts[0] == ".github" and parts[1] == "actions" and parts[2]:
        return "/".join(parts[:3])
    return path


def _referenced_local_paths(text: str) -> list[str]:
    paths: list[str] = []
    for match in _LOCAL_WORKFLOW_USES.finditer(text):
        paths.append(match.group(1).rstrip("'\""))
    for match in _LOCAL_ACTION_PATH.finditer(text):
        path = _action_directory(match.group(1).rstrip("'\".,)"))
        if path not in paths:
            paths.append(path)
    return paths


def workflow_file_changed(source_root: str, pin_sha: str, target_sha: str, filename: str) -> bool:
    path = f".github/workflows/{filename}"
    target_text = _show_file(source_root, target_sha, path)
    if target_text is None:
        return False
    if _paths_changed(source_root, pin_sha, target_sha, [path]):
        return True
    return _paths_changed(
        source_root,
        pin_sha,
        target_sha,
        _referenced_local_paths(target_text),
    )


def _has_pull_request_token(value: str) -> bool:
    return "pull_request" in re.findall(r"[A-Za-z0-9_-]+", value)


def triggers_pull_request(text: str) -> bool:
    lines = text.splitlines()
    for index, line in enumerate(lines):
        code = _code_line(line)
        if _indent(line) != 0 or not code.strip():
            continue
        if not re.match(r"""['"]?on['"]?\s*:""", code.strip()):
            continue
        value = code.strip().partition(":")[2].strip()
        if value and _has_pull_request_token(value):
            return True
        child_indent: int | None = None
        for later in lines[index + 1 :]:
            later_code = _code_line(later)
            if not later_code.strip():
                continue
            if _indent(later) == 0:
                break
            if child_indent is None:
                child_indent = _indent(later)
            if _indent(later) != child_indent:
                continue
            token = later_code.strip()
            if re.match(r"""['"]?pull_request['"]?\s*:""", token):
                return True
            if re.match(r"""-\s+['"]?pull_request['"]?\s*$""", token):
                return True
            if token.startswith("[") and _has_pull_request_token(token):
                return True
        return False
    return False


def _mapping_under(lines: list[str], key_index: int, end: int) -> dict[str, str]:
    key_indent = _indent(lines[key_index])
    mapping: dict[str, str] = {}
    child_indent: int | None = None
    pending: str | None = None
    chunks: list[str] = []
    index = key_index + 1
    while index < end:
        raw = lines[index]
        code = _code_line(raw)
        if not code.strip():
            index += 1
            continue
        indent = _indent(raw)
        if indent <= key_indent:
            break
        if child_indent is None:
            child_indent = indent
        if indent == child_indent:
            if pending is not None:
                mapping[pending] = "\n".join(chunks).strip()
            match = re.match(r"([A-Za-z0-9_-]+)\s*:(.*)$", code.strip())
            if match is None:
                pending = None
                chunks = []
            else:
                pending = match.group(1)
                rest = match.group(2).strip()
                chunks = [rest] if rest else []
        elif pending is not None and indent > child_indent:
            chunks.append(code.strip())
        index += 1
    if pending is not None:
        mapping[pending] = "\n".join(chunks).strip()
    return mapping


def _with_for_uses(lines: list[str], index: int) -> dict[str, str]:
    column = lines[index].find("uses:")
    if column < 0:
        return {}
    start = index
    cursor = index - 1
    while cursor >= 0:
        code = _code_line(lines[cursor])
        if not code.strip():
            cursor -= 1
            continue
        if _indent(lines[cursor]) < column:
            break
        start = cursor
        cursor -= 1
    end = len(lines)
    cursor = index + 1
    while cursor < len(lines):
        code = _code_line(lines[cursor])
        if not code.strip():
            cursor += 1
            continue
        if _indent(lines[cursor]) < column:
            end = cursor
            break
        cursor += 1
    for cursor in range(start, end):
        code = _code_line(lines[cursor])
        if not code.strip():
            continue
        if _indent(lines[cursor]) == column and re.match(r"with\s*:", code.strip()):
            return _mapping_under(lines, cursor, end)
    return {}


_PRIVATE_DEPS_WORKFLOWS = frozenset({"ts-ci.yml", "ts-release.yml"})


def _blank_private_deps(with_map: dict[str, str]) -> bool:
    if "enable-private-deps" not in with_map:
        return False
    if not _is_true(with_map["enable-private-deps"]):
        return False
    return _is_blank(with_map.get("private-deps-repos"))


def _split_comment(rest: str) -> tuple[str, str | None]:
    idx = rest.find("#")
    if idx < 0:
        return rest, None
    return rest[:idx], rest[idx + 1 :]


def _format_comment(comment: str | None, version: str) -> str:
    if comment is None:
        return f"  # {version}"
    whitespace = re.match(r"\s*", comment).group(0)  # type: ignore[union-attr]
    body = comment[len(whitespace) :]
    if not body:
        spacer = whitespace or " "
        return f"#{spacer}{version}"
    parts = body.split(None, 1)
    first = parts[0]
    trail = parts[1] if len(parts) > 1 else ""
    if _VERSION_TOKEN.match(first):
        rewritten = version + (f" {trail}" if trail else "")
    else:
        rewritten = f"{version} {body}"
    return f"#{whitespace}{rewritten}"


def _replace_pin_line(match: re.Match[str], sha: str, version: str) -> str:
    before, comment = _split_comment(match.group("rest"))
    return (
        match.group("prefix")
        + match.group("quote")
        + (
            f"{match.group('owner')}/{match.group('repo')}/.github/workflows/"
            f"{match.group('file')}@{sha}"
        )
        + match.group("endquote")
        + before
        + _format_comment(comment, version)
    )


def _comment_version(rest: str) -> Version | None:
    _before, comment = _split_comment(rest)
    if comment is None:
        return None
    body = comment.lstrip()
    if not body:
        return None
    token = body.split(None, 1)[0]
    if not _VERSION_TOKEN.match(token):
        return None
    return Version.parse(token)


def _major_pin_block(
    source_root: str | None,
    pin_sha: str,
    rest: str,
    version: str,
    allow_major: bool,
) -> str | None:
    """Skip a cross-major pin move unless the caller allowed it.

    An uncommented pin may move only when it is already a descendant of the
    target major's annotated ``vN.0.0`` tag, or that tag is absent and the
    caller set allow-major. ``allow_major`` defaults to true for direct
    ``process_repo`` callers so the existing tagless checkout tests still
    update uncommented pins; the CLI passes the real flag and defaults to false.
    """
    if allow_major or source_root is None:
        return None
    target = Version.parse(version)
    if target is None:
        return None
    commented = _comment_version(rest)
    if commented is not None:
        if commented.major < target.major:
            return "lower major"
        return None
    baseline_name = f"v{target.major}.0.0"
    if _tag_type(source_root, baseline_name) != "tag":
        return "target major tag missing"
    baseline = _peel(source_root, baseline_name)
    relation = commit_relation(source_root, pin_sha, baseline)
    if relation in {"descendant", "same"}:
        return None
    return "not on target major"


def _pin_skip_reason(
    filename: str,
    pin_sha: str,
    *,
    target_sha: str,
    relation_fn,
    changed_fn,
    frozen: frozenset[str],
    triggers_pr: bool,
    with_map: dict[str, str],
    rest: str = "",
    version: str = "",
    allow_major: bool = True,
    source_root: str | None = None,
) -> str | None:
    if filename in OIDC_WORKFLOWS:
        return "oidc"
    if filename in frozen:
        return "freeze"
    if filename == "version-bump.yml" and triggers_pr:
        return "version-bump pull_request"
    if filename in _PRIVATE_DEPS_WORKFLOWS and _blank_private_deps(with_map):
        return "private-deps"
    major_block = _major_pin_block(source_root, pin_sha, rest, version, allow_major)
    if major_block:
        return major_block
    if pin_sha.lower() == target_sha.lower():
        return "unchanged"
    relation = relation_fn(pin_sha)
    if relation == "same":
        return "unchanged"
    if relation == "descendant":
        return "downgrade"
    if relation == "diverged":
        return "diverged"
    if relation != "ancestor":
        return relation or "missing"
    if not changed_fn(filename, pin_sha):
        return "unchanged-file"
    return None


def rewrite_workflow(
    text: str,
    *,
    org: str,
    target_sha: str,
    version: str,
    changed_fn,
    relation_fn,
    frozen=(),
    allow_major: bool = True,
    source_root: str | None = None,
) -> RewriteResult:
    frozen_set = frozenset(frozen)
    lines = text.splitlines()
    triggers_pr = triggers_pull_request(text)
    updated: list[str] = []
    skipped: list[tuple[str, str]] = []
    target = target_sha.lower()
    for index, line in enumerate(lines):
        match = _PIN_RE.match(line)
        if match is None:
            continue
        if match.group("quote") != match.group("endquote"):
            continue
        if match.group("owner") != org or match.group("repo") != "public-workflows":
            continue
        filename = match.group("file")
        reason = _pin_skip_reason(
            filename,
            match.group("sha"),
            target_sha=target,
            relation_fn=relation_fn,
            changed_fn=changed_fn,
            frozen=frozen_set,
            triggers_pr=triggers_pr,
            with_map=_with_for_uses(lines, index),
            rest=match.group("rest"),
            version=version,
            allow_major=allow_major,
            source_root=source_root,
        )
        if reason:
            skipped.append((filename, reason))
            continue
        lines[index] = _replace_pin_line(match, target, version)
        updated.append(filename)
    names = tuple(dict.fromkeys(updated))
    if not names:
        return RewriteResult(text, (), tuple(skipped))
    newline = "\r\n" if "\r\n" in text else "\n"
    rewritten = newline.join(lines)
    if text.endswith(("\n", "\r\n")):
        rewritten += newline
    return RewriteResult(rewritten, names, tuple(skipped))


def parse_opt_out(text: str | None) -> OptOut:
    if text is None or not text.strip():
        return OptOut(False, frozenset())
    freeze_all = False
    freeze: list[str] = []
    in_freeze = False
    freeze_indent = -1
    for line in text.splitlines():
        code = _code_line(line)
        if not code.strip():
            continue
        indent = _indent(line)
        if in_freeze and indent >= freeze_indent and code.strip().startswith("-"):
            item = _unquote(code.strip()[1:].strip())
            if item:
                freeze.append(item)
            continue
        in_freeze = False
        match = re.match(r"([A-Za-z0-9_-]+)\s*:(.*)$", code.strip())
        if match is None:
            continue
        key, raw_value = match.group(1), match.group(2).strip()
        if key == "opt_out":
            scalar = _scalar(raw_value)
            if scalar not in {"true", "false"}:
                raise OptOutError(f"opt_out value {raw_value!r} is not true or false")
            freeze_all = scalar == "true"
        elif key == "freeze":
            if raw_value.startswith("["):
                inner = raw_value.strip()[1:]
                if inner.endswith("]"):
                    inner = inner[:-1]
                for part in inner.split(","):
                    item = _unquote(part.strip())
                    if item:
                        freeze.append(item)
            else:
                in_freeze = True
                freeze_indent = indent
    return OptOut(freeze_all, frozenset(freeze))


def _block_is_github_actions(lines: list[str], start: int, end: int) -> bool:
    for line in lines[start:end]:
        code = _code_line(line).strip()
        match = re.match(r"-?\s*package-ecosystem\s*:\s*(.*)$", code)
        if match and _scalar(match.group(1)) == "github-actions":
            return True
    return False


def _github_actions_spans(lines: list[str]) -> list[tuple[int, int]]:
    updates_at = None
    for index, line in enumerate(lines):
        if _code_line(line).strip().startswith("updates:"):
            updates_at = index
            break
    if updates_at is None:
        return []
    updates_indent = _indent(lines[updates_at])
    item_starts: list[int] = []
    item_indent = None
    for index in range(updates_at + 1, len(lines)):
        code = _code_line(lines[index])
        if not code.strip():
            continue
        indent = _indent(lines[index])
        if indent < updates_indent:
            break
        if code.lstrip().startswith("-"):
            if item_indent is None:
                item_indent = indent
            if indent == item_indent:
                item_starts.append(index)
    spans: list[tuple[int, int]] = []
    for number, start in enumerate(item_starts):
        end = item_starts[number + 1] if number + 1 < len(item_starts) else len(lines)
        for index in range(start + 1, end):
            code = _code_line(lines[index])
            if not code.strip():
                continue
            indent = _indent(lines[index])
            if indent < updates_indent or (
                indent == updates_indent and not code.lstrip().startswith("-")
            ):
                end = index
                break
        if _block_is_github_actions(lines, start, end):
            spans.append((start, end))
    return spans


def _key_indent(line: str) -> int:
    base = _indent(line)
    stripped = line.lstrip()
    if stripped.startswith("- "):
        return base + 2
    if stripped.startswith("-"):
        return base + 1
    return base


def _ignore_names(lines: list[str], start: int, end: int) -> set[str]:
    names: set[str] = set()
    for line in lines[start:end]:
        code = _code_line(line).strip()
        match = re.match(r"-?\s*dependency-name\s*:\s*(.*)$", code)
        if match:
            names.add(_scalar(match.group(1)))
    return names


def _ignore_region(lines: list[str], start: int, end: int) -> tuple[int, int, int] | None:
    ignore_at = None
    key_indent = None
    for index in range(start, end):
        code = _code_line(lines[index]).strip()
        if re.match(r"ignore\s*:", code):
            ignore_at = index
            key_indent = _key_indent(lines[index]) if lines[index].lstrip().startswith("-") else _indent(lines[index])
            break
    if ignore_at is None or key_indent is None:
        return None
    region_end = end
    for index in range(ignore_at + 1, end):
        code = _code_line(lines[index])
        if not code.strip():
            continue
        indent = _indent(lines[index])
        if indent <= key_indent and not code.lstrip().startswith("-"):
            region_end = index
            break
    return ignore_at, region_end, key_indent


def _flow_dependency_names(flow: str) -> list[str]:
    names: list[str] = []
    for match in re.finditer(
        r"dependency-name\s*:\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s,}\]]+))",
        flow,
    ):
        raw = next(group for group in match.groups() if group is not None)
        name = _scalar(raw)
        if name and name not in names:
            names.append(name)
    return names


def insert_dependabot_ignore(text: str, *, dependency_name: str) -> str | None:
    lines = text.splitlines()
    spans = _github_actions_spans(lines)
    if not spans:
        return None
    edits: list[tuple[int, int, list[str]]] = []
    for start, end in spans:
        if dependency_name in _ignore_names(lines, start, end):
            continue
        region = _ignore_region(lines, start, end)
        if region is None:
            key_indent = _key_indent(lines[start])
            pad = " " * key_indent
            edits.append(
                (
                    end,
                    0,
                    [
                        f"{pad}ignore:",
                        f'{pad}  - dependency-name: "{dependency_name}"',
                    ],
                )
            )
            continue
        ignore_at, region_end, key_indent = region
        ignore_code = _code_line(lines[ignore_at]).strip()
        pad = " " * key_indent
        flow = re.match(r"ignore\s*:\s*(\[.*\])\s*$", ignore_code)
        if flow:
            names = _flow_dependency_names(flow.group(1))
            if dependency_name not in names:
                names.append(dependency_name)
            edits.append(
                (
                    ignore_at,
                    1,
                    [f"{pad}ignore:"]
                    + [f'{pad}  - dependency-name: "{name}"' for name in names],
                )
            )
            continue
        item_indent = key_indent + 2
        for index in range(ignore_at + 1, region_end):
            code = _code_line(lines[index])
            if code.lstrip().startswith("-"):
                item_indent = _indent(lines[index])
                break
        edits.append(
            (
                region_end,
                0,
                [" " * item_indent + f'- dependency-name: "{dependency_name}"'],
            )
        )
    if not edits:
        return text
    for at, delete_count, new_lines in reversed(edits):
        lines[at : at + delete_count] = new_lines
    newline = "\r\n" if "\r\n" in text else "\n"
    rewritten = newline.join(lines)
    if text.endswith(("\n", "\r\n")):
        rewritten += newline
    return rewritten


def public_text_violation(text: str, private_names) -> str | None:
    match = _LINEAR_ID.search(text)
    if match:
        return f"linear id {match.group(0)}"
    for name in private_names:
        if not name or name == "public-workflows":
            continue
        if re.search(rf"(?<![A-Za-z0-9_.-]){re.escape(name)}(?![A-Za-z0-9_.-])", text):
            return f"private repository {name}"
    return None


def render_pr_title(version: str) -> str:
    return f"chore: repin public-workflows to {version}"


def render_pr_body(version: str, sha: str, filenames) -> str:
    lines = [f"- {name}" for name in sorted(set(filenames))]
    marker = f"<!-- repin-public-workflows version={version} sha={sha} -->"
    listing = "\n".join(lines)
    return f"{listing}\n\n{sha}\n\n{marker}\n"


def render_commit_message(version: str, sha: str, filenames) -> str:
    return render_pr_title(version) + "\n\n" + render_pr_body(version, sha, filenames)


def parse_marker(body: str) -> tuple[str, str] | None:
    match = _MARKER_RE.search(body or "")
    if match is None:
        return None
    return match.group(1), match.group(2)


def _version_newer(current: str, recorded: str) -> bool:
    left = Version.parse(current)
    right = Version.parse(recorded)
    if left is None or right is None:
        return False
    return left > right


def require_repin_ref(ref: str, *, default_branch: str) -> str:
    cleaned = ref.strip()
    branch = cleaned[len("refs/heads/") :] if cleaned.startswith("refs/heads/") else cleaned
    full = cleaned if cleaned.startswith("refs/heads/") else f"refs/heads/{cleaned}"
    if branch == default_branch or full == f"refs/heads/{default_branch}":
        raise RefusedRef(ref)
    if branch != REPIN_BRANCH or full != REPIN_REF:
        raise RefusedRef(ref)
    return REPIN_REF


def _redact(text: str) -> str:
    redacted = text or ""
    for key in ("GH_TOKEN", "GITHUB_TOKEN"):
        token = os.environ.get(key)
        if token:
            redacted = redacted.replace(token, "[redacted]")
    return redacted


def _error_status(stdout: str, stderr: str) -> int:
    for blob in (stdout, stderr):
        if not blob:
            continue
        try:
            data = json.loads(blob)
        except json.JSONDecodeError:
            data = None
        if isinstance(data, dict):
            status = data.get("status")
            if isinstance(status, int):
                return status
            if isinstance(status, str) and status.isdigit():
                return int(status)
            message = str(data.get("message", "")).lower()
            if "not found" in message:
                return 404
            if "forbidden" in message or "resource not accessible" in message:
                return 403
        lowered = blob.lower()
        if "not found" in lowered:
            return 404
        if "forbidden" in lowered or "resource not accessible" in lowered:
            return 403
    return 1


def _default_runner(args: list[str], input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        input=input_text,
        text=True,
        capture_output=True,
        check=False,
    )


def _ref_object_sha(data) -> str | None:
    """A git ref lookup that matches a prefix returns a JSON array, not one object."""
    if not isinstance(data, dict):
        return None
    obj = data.get("object")
    if not isinstance(obj, dict):
        return None
    sha = obj.get("sha")
    return sha if isinstance(sha, str) else None


class GhGitHub:
    """GitHub operations through ``gh api``. The runner is replaceable in tests."""

    def __init__(self, runner=None):
        self._runner = runner or _default_runner

    def _api(self, method: str, path: str, payload: dict | None = None):
        args = ["gh", "api"]
        if method != "GET":
            args.extend(["--method", method])
        args.append(path)
        input_text = None
        if payload is not None:
            args.extend(["--input", "-"])
            input_text = json.dumps(payload)
        proc = self._runner(args, input_text=input_text)
        stdout = proc.stdout or ""
        stderr = proc.stderr or ""
        if proc.returncode != 0:
            raise GitHubError(_error_status(stdout, stderr), _redact(stdout or stderr or "gh api failed")[:500])
        if not stdout.strip():
            return None
        return json.loads(stdout)

    def list_repos(self, org: str) -> list[dict]:
        args = [
            "gh",
            "api",
            "--paginate",
            f"orgs/{org}/repos?per_page=100",
            "--jq",
            ".[] | {name,archived,fork,is_template,private,visibility,default_branch}",
        ]
        proc = self._runner(args, input_text=None)
        if proc.returncode != 0:
            raise GitHubError(
                _error_status(proc.stdout or "", proc.stderr or ""),
                _redact(proc.stderr or proc.stdout or "gh api failed")[:500],
            )
        repos: list[dict] = []
        for line in (proc.stdout or "").splitlines():
            line = line.strip()
            if not line:
                continue
            data = json.loads(line)
            if isinstance(data, list):
                repos.extend(data)
            else:
                repos.append(data)
        return [_normalize_repo(org, item) for item in repos]

    def list_workflows(self, full_name: str, ref: str) -> list[str] | None:
        try:
            data = self._api(
                "GET",
                f"repos/{full_name}/contents/.github/workflows?ref={quote(ref, safe='')}",
            )
        except GitHubError as exc:
            if exc.status == 404:
                return None
            raise
        if not isinstance(data, list):
            return None
        return [item["name"] for item in data if item.get("type") == "file"]

    def get_file(self, full_name: str, path: str, ref: str) -> str | None:
        try:
            data = self._api(
                "GET",
                f"repos/{full_name}/contents/{quote(path, safe='/')}?ref={quote(ref, safe='')}",
            )
        except GitHubError as exc:
            if exc.status == 404:
                return None
            raise
        if not isinstance(data, dict):
            return None
        content = data.get("content") or ""
        if data.get("encoding") == "base64":
            return base64.b64decode(content).decode("utf-8")
        return content

    def branch_sha(self, full_name: str, branch: str) -> str | None:
        try:
            data = self._api("GET", f"repos/{full_name}/git/ref/heads/{quote(branch, safe='/')}")
        except GitHubError as exc:
            # An empty repository answers 409, not 404, on the git ref API.
            if exc.status in {404, 409}:
                return None
            raise
        return _ref_object_sha(data)

    def ref_sha(self, full_name: str, branch: str) -> str | None:
        try:
            data = self._api("GET", f"repos/{full_name}/git/ref/heads/{quote(branch, safe='/')}")
        except GitHubError as exc:
            if exc.status == 404:
                return None
            raise
        return _ref_object_sha(data)

    def compare(self, full_name: str, base: str, head: str) -> dict:
        data = self._api(
            "GET",
            f"repos/{full_name}/compare/{quote(base, safe='')}...{quote(head, safe='')}",
        )
        commits = []
        for item in data.get("commits") or []:
            author = item.get("author") or {}
            commits.append({"author_login": author.get("login")})
        total = data.get("total_commits")
        truncated = isinstance(total, int) and total > len(commits)
        if total is None and len(commits) >= 250:
            truncated = True
        return {"commits": commits, "truncated": truncated}

    def commit_files(
        self,
        full_name: str,
        *,
        branch: str,
        default_branch: str,
        parent_sha: str,
        files: dict[str, str],
        message: str,
        force: bool,
    ) -> str:
        ref = require_repin_ref(branch, default_branch=default_branch)
        parent = self._api("GET", f"repos/{full_name}/git/commits/{parent_sha}")
        entries = []
        for path, content in files.items():
            blob = self._api(
                "POST",
                f"repos/{full_name}/git/blobs",
                {"content": content, "encoding": "utf-8"},
            )
            entries.append({"path": path, "mode": "100644", "type": "blob", "sha": blob["sha"]})
        tree = self._api(
            "POST",
            f"repos/{full_name}/git/trees",
            {"base_tree": parent["tree"]["sha"], "tree": entries},
        )
        commit = self._api(
            "POST",
            f"repos/{full_name}/git/commits",
            {"message": message, "tree": tree["sha"], "parents": [parent_sha]},
        )
        if force:
            self._api(
                "PATCH",
                f"repos/{full_name}/git/refs/heads/{REPIN_BRANCH}",
                {"sha": commit["sha"], "force": True},
            )
        else:
            self._api("POST", f"repos/{full_name}/git/refs", {"ref": ref, "sha": commit["sha"]})
        return commit["sha"]

    def find_prs(self, full_name: str, head: str, state: str) -> list[dict]:
        query = urlencode({"head": head, "state": state, "per_page": "100"})
        data = self._api("GET", f"repos/{full_name}/pulls?{query}")
        return [_normalize_pr(item) for item in data or []]

    def create_pr(self, full_name: str, *, head: str, base: str, title: str, body: str) -> dict:
        if head != REPIN_BRANCH:
            raise RefusedRef(head)
        data = self._api(
            "POST",
            f"repos/{full_name}/pulls",
            {"title": title, "head": head, "base": base, "body": body},
        )
        return _normalize_pr(data)

    def update_pr(self, full_name: str, number: int, *, title: str, body: str) -> None:
        self._api(
            "PATCH",
            f"repos/{full_name}/pulls/{number}",
            {"title": title, "body": body},
        )

    def list_open_prs(self, full_name: str) -> list[dict]:
        data = self._api("GET", f"repos/{full_name}/pulls?state=open&per_page=100")
        found = []
        for item in data or []:
            user = item.get("user") or {}
            found.append({"number": item.get("number"), "user_login": user.get("login")})
        return found

    def pull_files(self, full_name: str, number: int) -> list[dict]:
        files: list[dict] = []
        page = 1
        while True:
            data = self._api(
                "GET",
                f"repos/{full_name}/pulls/{number}/files?per_page=100&page={page}",
            )
            if not data:
                break
            for item in data:
                files.append({"filename": item.get("filename") or "", "patch": item.get("patch") or ""})
            if len(data) < 100:
                break
            page += 1
        return files

    def close_pr(self, full_name: str, number: int, comment: str) -> None:
        self._api("POST", f"repos/{full_name}/issues/{number}/comments", {"body": comment})
        self._api("PATCH", f"repos/{full_name}/pulls/{number}", {"state": "closed"})


def _normalize_repo(org: str, item: dict) -> dict:
    name = item.get("name") or ""
    private = bool(item.get("private"))
    visibility = item.get("visibility")
    if visibility == "private":
        private = True
    if visibility not in {"public", "private", "internal"}:
        visibility = "private" if private else "public"
    return {
        "name": name,
        "full_name": item.get("full_name") or f"{org}/{name}",
        "archived": bool(item.get("archived")),
        "fork": bool(item.get("fork")),
        "is_template": bool(item.get("is_template")),
        "private": private,
        "visibility": visibility,
        "default_branch": item.get("default_branch") or "main",
    }


def _is_public_repo(repo: dict) -> bool:
    visibility = repo.get("visibility")
    if visibility in {"private", "internal"}:
        return False
    if repo.get("private"):
        return False
    return True


def _published_text(title: str, body: str, message: str) -> str:
    return "\n".join((REPIN_BRANCH, title, body, message))


def _normalize_pr(item: dict) -> dict:
    return {
        "number": item.get("number"),
        "title": item.get("title") or "",
        "body": item.get("body") or "",
        "merged": bool(item.get("merged") or item.get("merged_at")),
    }


def _is_sandbox(name: str) -> bool:
    lowered = name.lower()
    return (
        lowered == "sandbox"
        or lowered.startswith("sandbox-")
        or lowered.endswith("-sandbox")
        or "-sandbox-" in lowered
    )


def _excluded(repo: dict) -> str | None:
    if repo.get("name") == "public-workflows":
        return "source repository"
    if repo.get("archived"):
        return "archived"
    if repo.get("fork"):
        return "fork"
    if repo.get("is_template"):
        return "template"
    if _is_sandbox(repo.get("name") or ""):
        return "sandbox"
    return None


def _pin_only_file(item: dict, org: str) -> bool:
    filename = item.get("filename") or ""
    patch = item.get("patch") or ""
    if not filename.startswith(".github/workflows/"):
        return False
    changed = [
        line[1:]
        for line in patch.splitlines()
        if line.startswith(("+", "-")) and not line.startswith(("+++", "---"))
    ]
    if not changed:
        return False
    for line in changed:
        match = _PIN_RE.match(line)
        if match is None:
            return False
        if match.group("owner") != org or match.group("repo") != "public-workflows":
            return False
    return True


def _foreign(compare: dict, bot_login: str) -> bool:
    if compare.get("truncated"):
        return True
    for commit in compare.get("commits") or []:
        if commit.get("author_login") != bot_login:
            return True
    return False


def _close_pin_only_dependabot(
    github,
    full_name: str,
    org: str,
    private_names,
    *,
    public: bool,
) -> str | None:
    if public:
        violation = public_text_violation(CLOSE_COMMENT, private_names)
        if violation:
            return "skipped dependabot close"
    for pr in github.list_open_prs(full_name):
        if pr.get("user_login") != "dependabot[bot]":
            continue
        files = github.pull_files(full_name, pr["number"])
        if files and all(_pin_only_file(item, org) for item in files):
            github.close_pr(full_name, pr["number"], CLOSE_COMMENT)
    return None


def _apply_commit(
    github,
    repo: dict,
    files: dict[str, str],
    message: str,
    *,
    force: bool,
    parent_sha: str,
) -> None:
    github.commit_files(
        repo["full_name"],
        branch=REPIN_BRANCH,
        default_branch=repo.get("default_branch") or "main",
        parent_sha=parent_sha,
        files=files,
        message=message,
        force=force,
    )


def process_repo(
    repo: dict,
    *,
    github,
    source_root: str,
    org: str,
    target_sha: str,
    version: str,
    bot_login: str,
    dry_run: bool,
    private_names,
    allow_major: bool = True,
) -> RepoResult:
    full = repo.get("full_name") or f"{org}/{repo.get('name', '')}"
    public = _is_public_repo(repo)

    def finish(status: str, detail: str) -> RepoResult:
        return RepoResult(full, status, detail, public)

    reason = _excluded(repo)
    if reason:
        return finish("skipped", reason)
    default_branch = repo.get("default_branch") or "main"
    try:
        parent_sha = github.branch_sha(full, default_branch)
        if not isinstance(parent_sha, str) or not parent_sha:
            return finish("skipped", "default branch ref missing")
        names = github.list_workflows(full, parent_sha)
        if names is None:
            return finish("skipped", "no workflow directory")
        opt = parse_opt_out(github.get_file(full, ".github/repin-public-workflows.yml", parent_sha))
        if opt.freeze_all:
            return finish("skipped", "opt_out")
        updates: dict[str, str] = {}
        updated_names: list[str] = []
        for name in names:
            if not name.endswith((".yml", ".yaml")):
                continue
            path = f".github/workflows/{name}"
            text = github.get_file(full, path, parent_sha)
            if text is None:
                continue
            rewritten = rewrite_workflow(
                text,
                org=org,
                target_sha=target_sha,
                version=version,
                changed_fn=lambda filename, pin_sha, root=source_root, target=target_sha: (
                    workflow_file_changed(root, pin_sha, target, filename)
                ),
                relation_fn=lambda pin_sha, root=source_root, target=target_sha: commit_relation(
                    root, pin_sha, target
                ),
                frozen=opt.freeze,
                allow_major=allow_major,
                source_root=source_root,
            )
            if rewritten.updated and rewritten.text != text:
                updates[path] = rewritten.text
                updated_names.extend(rewritten.updated)
        if not updated_names:
            return finish("skipped", "no pin changes")
        dependabot = github.get_file(full, ".github/dependabot.yml", parent_sha)
        if dependabot is not None:
            edited = insert_dependabot_ignore(
                dependabot,
                dependency_name=f"{org}/public-workflows/.github/workflows/*",
            )
            if edited is not None and edited != dependabot:
                updates[".github/dependabot.yml"] = edited
        names_out = tuple(dict.fromkeys(updated_names))
        title = render_pr_title(version)
        body = render_pr_body(version, target_sha, names_out)
        message = render_commit_message(version, target_sha, names_out)
        if _is_public_repo(repo):
            violation = public_text_violation(
                _published_text(title, body, message),
                private_names,
            )
            if violation:
                return finish("failed", "refusing unsafe text")
        head = f"{org}:{REPIN_BRANCH}"
        open_prs = github.find_prs(full, head, "open")
        if open_prs:
            return _sync_existing(
                repo,
                github,
                open_pr=open_prs[0],
                create=False,
                title=title,
                body=body,
                message=message,
                files=updates,
                detail=", ".join(names_out),
                bot_login=bot_login,
                dry_run=dry_run,
                org=org,
                private_names=private_names,
                parent_sha=parent_sha,
            )
        closed = [pr for pr in github.find_prs(full, head, "closed") if not pr.get("merged")]
        if closed:
            recorded = parse_marker(closed[0].get("body") or "")
            if recorded is None or not _version_newer(version, recorded[0]):
                return finish("skipped", "closed pull request at this version")
        return _sync_existing(
            repo,
            github,
            open_pr=None,
            create=True,
            title=title,
            body=body,
            message=message,
            files=updates,
            detail=", ".join(names_out),
            bot_login=bot_login,
            dry_run=dry_run,
            org=org,
            private_names=private_names,
            parent_sha=parent_sha,
        )
    except OptOutError as exc:
        return finish("failed", str(exc))
    except RefusedRef as exc:
        return finish("failed", f"refused ref {exc}")
    except GitHubError as exc:
        return finish("failed", f"HTTP {exc.status}: {_redact(exc.message)}")
    except Exception as exc:  # one repository must not stop the others
        return finish("failed", f"{type(exc).__name__}: {exc}")


def _sync_existing(
    repo: dict,
    github,
    *,
    open_pr: dict | None,
    create: bool,
    title: str,
    body: str,
    message: str,
    files: dict[str, str],
    detail: str,
    bot_login: str,
    dry_run: bool,
    org: str,
    private_names,
    parent_sha: str,
) -> RepoResult:
    full = repo["full_name"]
    public = _is_public_repo(repo)
    default_branch = repo.get("default_branch") or "main"
    existing = github.ref_sha(full, REPIN_BRANCH)
    # A leftover branch after a squash or rebase merge has no open pull request.
    # Pause only while a pull request is open; otherwise replace the branch.
    if open_pr is not None:
        try:
            compare = github.compare(full, default_branch, REPIN_BRANCH)
        except GitHubError as exc:
            if exc.status != 404:
                raise
            compare = {"commits": [], "truncated": False}
        if _foreign(compare, bot_login):
            return RepoResult(full, "paused", "foreign commits on chore/repin-public-workflows", public)
    if dry_run:
        verb = "update" if open_pr else "create"
        return RepoResult(full, "succeeded", f"dry-run would {verb} {detail}", public)
    tip = github.branch_sha(full, default_branch)
    if tip != parent_sha:
        return RepoResult(full, "failed", "default branch moved before write", public)
    _apply_commit(
        github,
        repo,
        files,
        message,
        force=existing is not None,
        parent_sha=parent_sha,
    )
    if open_pr is not None:
        github.update_pr(full, open_pr["number"], title=title, body=body)
    elif create:
        github.create_pr(full, head=REPIN_BRANCH, base=default_branch, title=title, body=body)
    note = _close_pin_only_dependabot(
        github,
        full,
        org,
        private_names,
        public=_is_public_repo(repo),
    )
    if note:
        detail = f"{detail}; {note}"
    return RepoResult(full, "succeeded", detail, public)


def run_repin(
    *,
    org: str,
    github,
    source_root: str,
    target_sha: str,
    version: str,
    bot_login: str,
    dry_run: bool,
    only,
    repos=None,
    github_for=None,
    allow_major: bool = True,
) -> list[RepoResult]:
    only_set = {name.strip() for name in only if name and name.strip()} if only else set()
    full_list = list(repos) if repos is not None else github.list_repos(org)
    private_names = [
        item["name"]
        for item in full_list
        if item.get("name") and item.get("name") != "public-workflows" and not _is_public_repo(item)
    ]
    selected = [item for item in full_list if not only_set or item.get("name") in only_set]
    results: list[RepoResult] = []
    for repo in selected:
        client = github_for(repo) if github_for else github
        result = process_repo(
            repo,
            github=client,
            source_root=source_root,
            org=org,
            target_sha=target_sha,
            version=version,
            bot_login=bot_login,
            dry_run=dry_run,
            private_names=private_names,
            allow_major=allow_major,
        )
        results.append(result)
    _print_results(results)
    return results


def _print_results(results: list[RepoResult]) -> None:
    counts = {"succeeded": 0, "skipped": 0, "paused": 0, "failed": 0}
    for result in results:
        if result.public:
            print(f"{result.repo}  {result.status}  {result.detail}")
        else:
            counts[result.status] = counts.get(result.status, 0) + 1
    parts = [f"{status}={count}" for status, count in counts.items() if count]
    if parts:
        print("private repositories: " + " ".join(parts))


def render_summary(results: list[RepoResult], *, dry_run: bool = False) -> str:
    groups = {"succeeded": [], "skipped": [], "paused": [], "failed": []}
    hidden = {"succeeded": 0, "skipped": 0, "paused": 0, "failed": 0}
    for result in results:
        if result.public:
            groups.setdefault(result.status, []).append(result)
        else:
            hidden[result.status] = hidden.get(result.status, 0) + 1
    lines = ["## public-workflows repin", ""]
    if dry_run:
        lines.extend(["Dry run: no refs, commits, or pull requests were written.", ""])
    for status, title in (
        ("succeeded", "Succeeded"),
        ("skipped", "Skipped"),
        ("paused", "Paused"),
        ("failed", "Failed"),
    ):
        lines.append(f"### {title}")
        if not groups.get(status):
            lines.append("- none")
        else:
            for result in groups[status]:
                lines.append(f"- {result.repo} — {result.detail}")
        lines.append("")
    parts = [f"{status}={count}" for status, count in hidden.items() if count]
    if parts:
        lines.append("private repositories: " + " ".join(parts))
        lines.append("")
    return "\n".join(lines)


def _append_summary(summary: str, env: dict[str, str]) -> None:
    path = env.get("GITHUB_STEP_SUMMARY")
    if not path:
        return
    text = summary if summary.endswith("\n") else summary + "\n"
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(text)


def _env_true(env: dict[str, str], name: str) -> bool:
    return env.get(name, "").strip().lower() == "true"


def main(argv: list[str] | None = None, *, env: dict[str, str] | None = None, github=None) -> int:
    env_map = os.environ if env is None else env
    parser = argparse.ArgumentParser(prog="repin_public_workflows")
    parser.add_argument("--tag", default=env_map.get("REPIN_TAG"))
    parser.add_argument("--source-root", default=env_map.get("REPIN_SOURCE_ROOT"))
    parser.add_argument("--org", default=env_map.get("REPIN_ORG", "praetorian-inc"))
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--allow-major-bump", action="store_true")
    parser.add_argument("--strict", action="store_true")
    parser.add_argument("--only", default=env_map.get("REPIN_ONLY", ""))
    parser.add_argument("--bot-login", default=env_map.get("REPIN_BOT_LOGIN", DEFAULT_BOT))
    args = parser.parse_args(argv)
    if not args.tag or not args.source_root:
        print("error: --tag and --source-root are required", file=sys.stderr)
        return 1
    dry_run = bool(args.dry_run) or _env_true(env_map, "REPIN_DRY_RUN")
    allow_major = bool(args.allow_major_bump) or _env_true(env_map, "REPIN_ALLOW_MAJOR")
    strict = bool(args.strict) or _env_true(env_map, "REPIN_STRICT")
    try:
        release = classify_release(
            args.source_root,
            args.tag,
            allow_major=allow_major,
            strict=strict,
        )
    except TagSkip as exc:
        summary = f"## public-workflows repin\n\nSkipped tag: {exc}\n"
        print(f"skipped tag: {exc}")
        print(summary)
        _append_summary(summary, env_map)
        return 0
    except TagError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    only = [part.strip() for part in (args.only or "").split(",") if part.strip()]
    client = github if github is not None else GhGitHub()
    try:
        results = run_repin(
            org=args.org,
            github=client,
            source_root=args.source_root,
            target_sha=release.sha,
            version=release.tag,
            bot_login=args.bot_login,
            dry_run=dry_run,
            only=only,
            allow_major=allow_major,
        )
    except GitHubError as exc:
        print(f"error: HTTP {exc.status}: {_redact(exc.message)}", file=sys.stderr)
        return 1
    summary = render_summary(results, dry_run=dry_run)
    print(summary)
    _append_summary(summary, env_map)
    return 1 if any(result.status == "failed" for result in results) else 0


if __name__ == "__main__":
    sys.exit(main())
