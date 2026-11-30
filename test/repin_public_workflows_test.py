#!/usr/bin/env python3
"""Observable tests for scripts/repin_public_workflows.py.

Stdlib only. No network. Run from the public-workflows checkout:

    python3 test/repin_public_workflows_test.py
"""

from __future__ import annotations

import contextlib
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))

import repin_public_workflows as repin  # noqa: E402

ORG = "praetorian-inc"
OLD = "AbCdEf0123456789AbCdEf0123456789AbCdEf01"
NEW = "B" * 40
LOW = NEW.lower()
VERSION = "v1.2.3"
BOT = "praetorian-ci-repin[bot]"
GLOB = f"{ORG}/public-workflows/.github/workflows/*"
LINEAR = re.compile(r"\b[A-Z][A-Z0-9]+-\d+\b")
SCRIPT = os.path.join(ROOT, "scripts", "repin_public_workflows.py")


def uses(filename, sha, tail=""):
    return f"    uses: {ORG}/public-workflows/.github/workflows/{filename}@{sha}{tail}"


def rewrite(
    text,
    *,
    relation="ancestor",
    changed=True,
    frozen=(),
    target=NEW,
    version=VERSION,
    allow_major=True,
    source_root=None,
):
    """Call rewrite_workflow with the relation and changed answers the case names."""

    def relation_fn(pin_sha, answer=relation):
        return answer(pin_sha) if callable(answer) else answer

    def changed_fn(filename, pin_sha, answer=changed):
        return answer(filename, pin_sha) if callable(answer) else answer

    return repin.rewrite_workflow(
        text,
        org=ORG,
        target_sha=target,
        version=version,
        changed_fn=changed_fn,
        relation_fn=relation_fn,
        frozen=frozen,
        allow_major=allow_major,
        source_root=source_root,
    )


def git_env():
    env = os.environ.copy()
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_SYSTEM"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_AUTHOR_NAME"] = "Tester"
    env["GIT_AUTHOR_EMAIL"] = "tester@example.com"
    env["GIT_COMMITTER_NAME"] = "Tester"
    env["GIT_COMMITTER_EMAIL"] = "tester@example.com"
    env.pop("GIT_DIR", None)
    env.pop("GIT_WORK_TREE", None)
    return env


def git(repo, *args):
    proc = subprocess.run(
        ["git", "-C", repo, *args],
        capture_output=True,
        text=True,
        check=False,
        env=git_env(),
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"git {' '.join(args)} failed ({proc.returncode}): {proc.stderr or proc.stdout}"
        )
    return proc.stdout.strip()


def init_repo():
    tmp = tempfile.TemporaryDirectory()
    repo = tmp.name
    git(repo, "init", "-b", "main")
    git(repo, "config", "user.email", "tester@example.com")
    git(repo, "config", "user.name", "Tester")
    git(repo, "config", "commit.gpgsign", "false")
    git(repo, "config", "tag.gpgsign", "false")
    return tmp, repo


def commit_files(repo, files, message):
    for rel, content in files.items():
        path = os.path.join(repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(content)
        git(repo, "add", "--", rel)
    git(repo, "commit", "-m", message)
    return git(repo, "rev-parse", "HEAD")


def caller_workflow(filename, sha):
    return (
        "name: caller\n"
        "on: push\n"
        "jobs:\n"
        "  run:\n"
        f"    uses: {ORG}/public-workflows/.github/workflows/{filename}@{sha}\n"
    )


def caller_repo(name="caller"):
    return {
        "name": name,
        "full_name": f"{ORG}/{name}",
        "default_branch": "main",
        "archived": False,
        "fork": False,
        "is_template": False,
        "private": False,
    }


class MemoryGitHub:
    """In-memory stand-in for the GitHub object. Does not invoke gh."""

    def __init__(self, files, *, opt_out=None, open_prs=None, closed_prs=None, ref=None, compare=None):
        self.files = dict(files)
        self.opt_out = opt_out
        self.open_prs = list(open_prs or [])
        self.closed_prs = list(closed_prs or [])
        self.ref = ref
        self.compare_result = compare or {
            "commits": [{"author_login": BOT}],
            "truncated": False,
        }
        self.commit_calls = []
        self.create_calls = []
        self.update_calls = []
        self.ref_writes = []

    def list_workflows(self, full_name, ref):
        return [
            path.rsplit("/", 1)[-1]
            for path in sorted(self.files)
            if path.startswith(".github/workflows/")
        ]

    def get_file(self, full_name, path, ref):
        if path == ".github/repin-public-workflows.yml":
            return self.opt_out
        return self.files.get(path)

    def find_prs(self, full_name, head, state):
        if head != f"{ORG}:{repin.REPIN_BRANCH}":
            return []
        if state == "open":
            return list(self.open_prs)
        if state == "closed":
            return list(self.closed_prs)
        return []

    def ref_sha(self, full_name, branch):
        if branch == repin.REPIN_BRANCH:
            return self.ref
        return None

    def compare(self, full_name, base, head):
        return self.compare_result

    def branch_sha(self, full_name, branch):
        return "c" * 40

    def commit_files(self, full_name, *, branch, default_branch, parent_sha, files, message, force):
        ref = repin.require_repin_ref(branch, default_branch=default_branch)
        self.ref_writes.append(ref)
        self.commit_calls.append(
            {
                "branch": branch,
                "ref": ref,
                "default_branch": default_branch,
                "files": dict(files),
                "message": message,
                "force": force,
            }
        )
        self.ref = "d" * 40
        return self.ref

    def create_pr(self, full_name, *, head, base, title, body):
        if head != repin.REPIN_BRANCH:
            raise repin.RefusedRef(head)
        pr = {
            "number": 1 + len(self.create_calls),
            "title": title,
            "body": body,
            "merged": False,
            "head": head,
            "base": base,
        }
        self.create_calls.append(pr)
        self.open_prs.append(pr)
        return pr

    def update_pr(self, full_name, number, *, title, body):
        self.update_calls.append({"number": number, "title": title, "body": body})
        for pr in self.open_prs:
            if pr["number"] == number:
                pr["title"] = title
                pr["body"] = body

    def list_open_prs(self, full_name):
        return []

    def pull_files(self, full_name, number):
        return []

    def close_pr(self, full_name, number, comment):
        raise AssertionError("close_pr was called")


class PinRewriteTest(unittest.TestCase):
    def test_ancestor_pin_is_rewritten_and_neighbors_stay(self):
        prefix = f"    uses: {ORG}/public-workflows/.github/workflows/ci.yml@"
        lines = [
            "name: demo",
            "on: push",
            "permissions:",
            "  contents: read",
            "jobs:",
            "  build:",
            "    if: github.event_name == 'push'",
            f"{prefix}{OLD}",
            f"{prefix}{OLD} # v0.9.0 keep trailing",
            f"{prefix}{OLD} # pinned for audit",
            "    with:",
            "      example: keep",
            "    secrets: inherit",
            f"    # uses: {ORG}/public-workflows/.github/workflows/ci.yml@{OLD}",
            f"    uses: {ORG}/public-workflows/.github/actions/setup@{OLD}",
            f"    uses: {ORG}/public-workflows/.github/workflows/ci.yml@v1.0.0",
            f"    uses: actions/checkout@{OLD}",
        ]
        text = "\n".join(lines) + "\n"
        result = rewrite(text, target=NEW)
        expected = [
            "name: demo",
            "on: push",
            "permissions:",
            "  contents: read",
            "jobs:",
            "  build:",
            "    if: github.event_name == 'push'",
            f"{prefix}{LOW}  # {VERSION}",
            f"{prefix}{LOW} # {VERSION} keep trailing",
            f"{prefix}{LOW} # {VERSION} pinned for audit",
            "    with:",
            "      example: keep",
            "    secrets: inherit",
            f"    # uses: {ORG}/public-workflows/.github/workflows/ci.yml@{OLD}",
            f"    uses: {ORG}/public-workflows/.github/actions/setup@{OLD}",
            f"    uses: {ORG}/public-workflows/.github/workflows/ci.yml@v1.0.0",
            f"    uses: actions/checkout@{OLD}",
        ]
        self.assertEqual(result.text, "\n".join(expected) + "\n")
        self.assertEqual(result.updated, ("ci.yml",))
        self.assertIn(f"# {VERSION}", result.text)
        self.assertNotIn(NEW, result.text)

    def test_hard_exclusions_leave_those_pins(self):
        leaderboard = "\n".join(
            [
                uses("leaderboard-metrics.yml", OLD),
                uses("leaderboard-backfill.yml", OLD),
                uses("ci.yml", OLD),
                "",
            ]
        )
        rewritten = rewrite(leaderboard)
        self.assertEqual(rewritten.updated, ("ci.yml",))
        for line in rewritten.text.splitlines():
            if "leaderboard-" in line:
                self.assertIn(OLD, line)
                self.assertNotIn(LOW, line)
            if line.startswith("    uses:") and "ci.yml" in line:
                self.assertIn(LOW, line)

        blocked = "\n".join(
            [
                "on:",
                "  pull_request:",
                "jobs:",
                "  bump:",
                uses("version-bump.yml", OLD),
                "",
            ]
        )
        self.assertEqual(rewrite(blocked).text, blocked)
        self.assertEqual(rewrite(blocked).updated, ())

        push_only = "\n".join(
            [
                "on:",
                "  push:",
                "jobs:",
                "  bump:",
                uses("version-bump.yml", OLD),
                "",
            ]
        )
        pushed = rewrite(push_only)
        self.assertEqual(pushed.updated, ("version-bump.yml",))
        self.assertIn(LOW, pushed.text)
        self.assertNotIn(OLD, pushed.text)

        cases = {
            "missing private-deps-repos": "\n".join(
                [
                    "on: push",
                    "jobs:",
                    "  ci:",
                    uses("ts-ci.yml", OLD),
                    "    with:",
                    "      enable-private-deps: true",
                    "",
                ]
            ),
            "blank private-deps-repos": "\n".join(
                [
                    "on: push",
                    "jobs:",
                    "  ci:",
                    uses("ts-ci.yml", OLD),
                    "    with:",
                    "      enable-private-deps: true",
                    '      private-deps-repos: ""',
                    "",
                ]
            ),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                result = rewrite(text)
                self.assertEqual(result.text, text)
                self.assertEqual(result.updated, ())

        allowed = "\n".join(
            [
                "on: push",
                "jobs:",
                "  ci:",
                uses("ts-ci.yml", OLD),
                "    with:",
                "      enable-private-deps: true",
                "      private-deps-repos: praetorian-inc/private-deps",
                "",
            ]
        )
        allowed_result = rewrite(allowed)
        self.assertEqual(allowed_result.updated, ("ts-ci.yml",))
        self.assertIn(LOW, allowed_result.text)

    def test_opt_out(self):
        none = repin.parse_opt_out(None)
        self.assertFalse(none.freeze_all)
        self.assertEqual(none.freeze, frozenset())
        text = uses("ci.yml", OLD) + "\n"
        self.assertIn(LOW, rewrite(text, frozen=none.freeze).text)

        frozen_all = repin.parse_opt_out("opt_out: true\n")
        self.assertTrue(frozen_all.freeze_all)

        listed = repin.parse_opt_out("freeze:\n  - ci.yml\n  - release.yml\n")
        self.assertFalse(listed.freeze_all)
        self.assertEqual(listed.freeze, frozenset({"ci.yml", "release.yml"}))
        both = "\n".join([uses("ci.yml", OLD), uses("release.yml", OLD), uses("other.yml", OLD), ""])
        held = rewrite(both, frozen=listed.freeze)
        self.assertEqual(held.updated, ("other.yml",))
        for line in held.text.splitlines():
            if "ci.yml" in line or "release.yml" in line:
                self.assertIn(OLD, line)
                self.assertNotIn(LOW, line)

        with self.assertRaises(repin.OptOutError):
            repin.parse_opt_out("opt_out: yes")

    def test_freeze_item_at_same_indent_as_freeze_key(self):
        cases = {
            "column zero": "freeze:\n- ci.yml\n",
            "indented key": "  freeze:\n  - ci.yml\n",
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                parsed = repin.parse_opt_out(text)
                self.assertFalse(parsed.freeze_all)
                self.assertEqual(parsed.freeze, frozenset({"ci.yml"}))

    def test_cross_major_pin_is_not_rewritten_unless_allowed(self):
        tmp, repo = init_repo()
        self.addCleanup(tmp.cleanup)
        pin = commit_files(repo, {".github/workflows/ci.yml": "before-v3\n"}, "before v3")
        commit_files(repo, {".github/workflows/ci.yml": "v3\n"}, "v3")
        git(repo, "tag", "-a", "v3.0.0", "-m", "v3.0.0")
        target = commit_files(repo, {".github/workflows/ci.yml": "v3.1\n"}, "v3.1")
        commented = uses("ci.yml", pin, " # v2.1.0") + "\n"
        held = rewrite(
            commented,
            target=target,
            version="v3.1.0",
            allow_major=False,
            source_root=repo,
        )
        self.assertEqual(held.updated, ())
        self.assertIn(pin, held.text)
        self.assertNotIn(target, held.text)
        self.assertIn("# v2.1.0", held.text)
        self.assertIn(("ci.yml", "lower major"), held.skipped)

        allowed = rewrite(
            commented,
            target=target,
            version="v3.1.0",
            allow_major=True,
            source_root=repo,
        )
        self.assertEqual(allowed.updated, ("ci.yml",))
        self.assertIn(target, allowed.text)
        self.assertNotIn(pin, allowed.text)

        uncommented = uses("ci.yml", pin) + "\n"
        blocked = rewrite(
            uncommented,
            target=target,
            version="v3.1.0",
            allow_major=False,
            source_root=repo,
        )
        self.assertEqual(blocked.updated, ())
        self.assertEqual(blocked.text, uncommented)
        self.assertNotIn(target, blocked.text)
        self.assertIn(("ci.yml", "not on target major"), blocked.skipped)


class AncestryTest(unittest.TestCase):
    def setUp(self):
        self.tmp, self.repo = init_repo()
        self.addCleanup(self.tmp.cleanup)
        self.first = commit_files(
            self.repo,
            {
                ".github/workflows/moved.yml": "one\n",
                ".github/workflows/still.yml": "same\n",
            },
            "first",
        )
        self.second = commit_files(
            self.repo,
            {".github/workflows/moved.yml": "two\n"},
            "second",
        )
        git(self.repo, "checkout", "-b", "side", self.first)
        self.side = commit_files(
            self.repo,
            {".github/workflows/moved.yml": "side\n"},
            "side",
        )
        git(self.repo, "checkout", "main")
        self.missing = "0123456789abcdef0123456789abcdef01234567"

    def test_commit_relation_and_file_changed(self):
        self.assertEqual(repin.commit_relation(self.repo, self.first, self.second), "ancestor")
        self.assertEqual(repin.commit_relation(self.repo, self.second, self.first), "descendant")
        self.assertEqual(repin.commit_relation(self.repo, self.side, self.second), "diverged")
        self.assertEqual(repin.commit_relation(self.repo, self.missing, self.second), "missing")
        self.assertEqual(repin.commit_relation(self.repo, self.second, self.second), "same")
        self.assertTrue(repin.workflow_file_changed(self.repo, self.first, self.second, "moved.yml"))
        self.assertFalse(repin.workflow_file_changed(self.repo, self.first, self.second, "still.yml"))

    def test_non_ancestor_and_unchanged_pins_are_not_rewritten(self):
        def rewrite_at(text, target):
            return repin.rewrite_workflow(
                text,
                org=ORG,
                target_sha=target,
                version=VERSION,
                relation_fn=lambda pin, root=self.repo, target=target: repin.commit_relation(
                    root, pin, target
                ),
                changed_fn=lambda filename, pin, root=self.repo, target=target: repin.workflow_file_changed(
                    root, pin, target, filename
                ),
            )

        cases = {
            "descendant": (uses("moved.yml", self.second) + "\n", self.first),
            "diverged": (uses("moved.yml", self.side) + "\n", self.second),
            "missing": (uses("moved.yml", self.missing) + "\n", self.second),
            "ancestor file unchanged": (uses("still.yml", self.first) + "\n", self.second),
        }
        for name, (text, target) in cases.items():
            with self.subTest(name=name):
                result = rewrite_at(text, target)
                self.assertEqual(result.updated, ())
                self.assertEqual(result.text, text)

        moved = uses("moved.yml", self.first) + "\n"
        updated = rewrite_at(moved, self.second)
        self.assertEqual(updated.updated, ("moved.yml",))
        self.assertIn(self.second, updated.text)
        self.assertNotIn(self.first, updated.text)

    def test_deleted_workflow_is_unchanged_and_local_refs_count(self):
        pin = commit_files(
            self.repo,
            {
                ".github/workflows/gone.yml": "gone\n",
                ".github/workflows/caller.yml": "uses: ./.github/actions/setup\n",
                ".github/actions/setup/action.yml": "v1\n",
                ".github/workflows/reusable.yml": "uses: ./.github/workflows/called.yml\n",
                ".github/workflows/called.yml": "called-v1\n",
                ".github/workflows/quiet.yml": "uses: ./.github/actions/untouched\n",
                ".github/actions/untouched/action.yml": "same\n",
            },
            "local refs",
        )
        git(self.repo, "rm", "--", ".github/workflows/gone.yml")
        target = commit_files(
            self.repo,
            {
                ".github/actions/setup/action.yml": "v2\n",
                ".github/workflows/called.yml": "called-v2\n",
            },
            "change referenced locals",
        )
        for filename in ("caller.yml", "reusable.yml", "quiet.yml"):
            self.assertEqual(
                git(self.repo, "show", f"{pin}:.github/workflows/{filename}"),
                git(self.repo, "show", f"{target}:.github/workflows/{filename}"),
            )
        missing = subprocess.run(
            ["git", "-C", self.repo, "cat-file", "-e", f"{target}:.github/workflows/gone.yml"],
            capture_output=True,
            text=True,
            check=False,
            env=git_env(),
        )
        self.assertNotEqual(missing.returncode, 0)
        cases = {
            "deleted at target": ("gone.yml", False),
            "local action changed": ("caller.yml", True),
            "local workflow changed": ("reusable.yml", True),
            "local action unchanged": ("quiet.yml", False),
        }
        for name, (filename, expected) in cases.items():
            with self.subTest(name=name):
                self.assertEqual(
                    repin.workflow_file_changed(self.repo, pin, target, filename),
                    expected,
                )


class DependabotTest(unittest.TestCase):
    def test_ignore_insertion(self):
        original = (
            "version: 2\n"
            "updates:\n"
            "  - package-ecosystem: github-actions\n"
            "    directory: /\n"
            "    ignore:\n"
            '      - dependency-name: "leaderboard-metrics.yml"\n'
            "  - package-ecosystem: pip\n"
            "    directory: /\n"
        )
        expected = (
            "version: 2\n"
            "updates:\n"
            "  - package-ecosystem: github-actions\n"
            "    directory: /\n"
            "    ignore:\n"
            '      - dependency-name: "leaderboard-metrics.yml"\n'
            f'      - dependency-name: "{GLOB}"\n'
            "  - package-ecosystem: pip\n"
            "    directory: /\n"
        )
        once = repin.insert_dependabot_ignore(original, dependency_name=GLOB)
        self.assertEqual(once, expected)
        self.assertIn('dependency-name: "leaderboard-metrics.yml"', once)
        twice = repin.insert_dependabot_ignore(once, dependency_name=GLOB)
        self.assertEqual(twice, once)
        self.assertEqual(twice.count(GLOB), 1)

        already = repin.insert_dependabot_ignore(expected, dependency_name=GLOB)
        self.assertEqual(already, expected)

        pip_only = (
            "version: 2\n"
            "updates:\n"
            "  - package-ecosystem: pip\n"
            "    directory: /\n"
        )
        self.assertIsNone(repin.insert_dependabot_ignore(pip_only, dependency_name=GLOB))

    def test_empty_ignore_list_is_replaced_with_workflows_glob(self):
        original = (
            "version: 2\n"
            "updates:\n"
            "  - package-ecosystem: github-actions\n"
            "    directory: /\n"
            "    ignore: []\n"
        )
        result = repin.insert_dependabot_ignore(original, dependency_name=GLOB)
        self.assertIsNotNone(result)
        self.assertNotIn("ignore: []", result)
        self.assertIn(GLOB, result)


class LifecycleTest(unittest.TestCase):
    def setUp(self):
        self.tmp, self.repo = init_repo()
        self.addCleanup(self.tmp.cleanup)
        self.pin = commit_files(
            self.repo,
            {
                ".github/workflows/alpha.yml": "alpha-v1\n",
                ".github/workflows/beta.yml": "beta-v1\n",
            },
            "pin",
        )
        self.target = commit_files(
            self.repo,
            {
                ".github/workflows/alpha.yml": "alpha-v2\n",
                ".github/workflows/beta.yml": "beta-v2\n",
            },
            "target",
        )

    def files(self):
        return {
            ".github/workflows/one.yml": caller_workflow("alpha.yml", self.pin),
            ".github/workflows/two.yml": caller_workflow("beta.yml", self.pin),
        }

    def process(self, github, *, dry_run=False, version=VERSION):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            result = repin.process_repo(
                caller_repo(),
                github=github,
                source_root=self.repo,
                org=ORG,
                target_sha=self.target,
                version=version,
                bot_login=BOT,
                dry_run=dry_run,
                private_names=[],
            )
        return result

    def test_one_pull_request_then_update_never_default_branch(self):
        github = MemoryGitHub(self.files())
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            results = repin.run_repin(
                org=ORG,
                github=github,
                source_root=self.repo,
                target_sha=self.target,
                version=VERSION,
                bot_login=BOT,
                dry_run=False,
                only=None,
                repos=[caller_repo()],
            )
        self.assertEqual(len(results), 1)
        self.assertEqual(results[0].status, "succeeded")
        self.assertEqual(len(github.create_calls), 1)
        self.assertEqual(github.create_calls[0]["head"], repin.REPIN_BRANCH)
        self.assertEqual(github.create_calls[0]["base"], "main")
        self.assertEqual(github.ref_writes, [repin.REPIN_REF])
        self.assertNotIn("refs/heads/main", github.ref_writes)
        committed = github.commit_calls[0]["files"]
        self.assertEqual(
            set(committed),
            {".github/workflows/one.yml", ".github/workflows/two.yml"},
        )
        for content in committed.values():
            self.assertIn(self.target, content)
            self.assertNotIn(self.pin, content)
        self.assertIsNone(LINEAR.search(github.create_calls[0]["title"]))
        self.assertIsNone(LINEAR.search(github.create_calls[0]["body"]))

        with contextlib.redirect_stdout(io.StringIO()):
            again = repin.process_repo(
                caller_repo(),
                github=github,
                source_root=self.repo,
                org=ORG,
                target_sha=self.target,
                version=VERSION,
                bot_login=BOT,
                dry_run=False,
                private_names=[],
            )
        self.assertEqual(again.status, "succeeded")
        self.assertEqual(len(github.create_calls), 1)
        self.assertEqual(len(github.update_calls), 1)
        self.assertEqual(len(github.open_prs), 1)
        self.assertTrue(all(ref == repin.REPIN_REF for ref in github.ref_writes))
        self.assertNotIn("refs/heads/main", github.ref_writes)

    def test_closed_unmerged_same_version_is_skipped(self):
        body = repin.render_pr_body(VERSION, self.target, ["alpha.yml", "beta.yml"])
        github = MemoryGitHub(
            self.files(),
            closed_prs=[{"number": 9, "title": "old", "body": body, "merged": False}],
        )
        result = self.process(github)
        self.assertEqual(result.status, "skipped")
        self.assertIn("closed pull request", result.detail)
        self.assertEqual(github.commit_calls, [])
        self.assertEqual(github.create_calls, [])
        self.assertEqual(github.update_calls, [])

    def test_foreign_commits_pause_only_while_a_pull_request_is_open(self):
        # A leftover chore/repin-public-workflows branch with foreign commits
        # and no open pull request is replaced. Pause only while a pull request
        # is open, so a squash-merged pull request whose branch was not deleted
        # does not block later tags.
        foreign = {"commits": [{"author_login": "human"}], "truncated": False}
        open_pr = [{"number": 4, "title": "open", "body": "", "merged": False}]
        cases = (
            ("open pull request", open_pr, False, "paused"),
            ("leftover branch dry-run", None, True, "succeeded"),
            ("leftover branch apply", None, False, "succeeded"),
        )
        for name, open_prs, dry_run, status in cases:
            with self.subTest(name=name):
                github = MemoryGitHub(
                    self.files(),
                    open_prs=open_prs,
                    ref="e" * 40,
                    compare=foreign,
                )
                result = self.process(github, dry_run=dry_run)
                self.assertEqual(result.status, status, result.detail)
                if status == "paused":
                    self.assertIn("foreign commits", result.detail)
                    self.assertEqual(github.commit_calls, [])
                    self.assertEqual(github.create_calls, [])
                    self.assertEqual(github.update_calls, [])
                    self.assertEqual(github.ref_writes, [])
                elif dry_run:
                    self.assertTrue(
                        result.detail.startswith("dry-run would create")
                        or result.detail.startswith("dry-run would update"),
                        result.detail,
                    )
                    self.assertNotIn("foreign", result.detail)
                    self.assertNotIn("refus", result.detail)
                    self.assertEqual(github.commit_calls, [])
                    self.assertEqual(github.create_calls, [])
                    self.assertEqual(github.update_calls, [])
                    self.assertEqual(github.ref_writes, [])
                else:
                    self.assertNotIn("foreign", result.detail)
                    self.assertNotIn("refus", result.detail)
                    self.assertEqual(len(github.commit_calls), 1)
                    self.assertEqual(github.commit_calls[0]["branch"], repin.REPIN_BRANCH)
                    self.assertEqual(len(github.create_calls), 1)
                    self.assertEqual(github.create_calls[0]["head"], repin.REPIN_BRANCH)
                    self.assertEqual(github.update_calls, [])
                    self.assertIn(repin.REPIN_REF, github.ref_writes)
                    self.assertNotIn("refs/heads/main", github.ref_writes)

    def test_dry_run_writes_nothing(self):
        github = MemoryGitHub(self.files())
        result = self.process(github, dry_run=True)
        self.assertEqual(result.status, "succeeded")
        self.assertIn("dry-run", result.detail)
        self.assertEqual(github.commit_calls, [])
        self.assertEqual(github.create_calls, [])
        self.assertEqual(github.update_calls, [])
        self.assertEqual(github.ref_writes, [])

    def test_opt_out_true_freezes_all_without_writes(self):
        github = MemoryGitHub(self.files(), opt_out="opt_out: true\n")
        result = self.process(github)
        self.assertEqual(result.status, "skipped")
        self.assertEqual(result.detail, "opt_out")
        self.assertEqual(github.commit_calls, [])
        self.assertEqual(github.create_calls, [])

    def test_require_repin_ref_rejects_other_branches(self):
        for ref in ("main", "refs/heads/main", "feature/other", "develop"):
            with self.subTest(ref=ref):
                with self.assertRaises(repin.RefusedRef):
                    repin.require_repin_ref(ref, default_branch="main")
        self.assertEqual(
            repin.require_repin_ref("chore/repin-public-workflows", default_branch="main"),
            repin.REPIN_REF,
        )
        self.assertEqual(
            repin.require_repin_ref(repin.REPIN_REF, default_branch="main"),
            repin.REPIN_REF,
        )

    def test_private_dot_github_name_does_not_refuse_a_changed_pin(self):
        """A private repo named .github must not fail a caller whose path mentions it."""

        def repo(name, *, private, visibility):
            item = caller_repo(name)
            item["private"] = private
            item["visibility"] = visibility
            return item

        self.assertIn(".github/", self.files()[".github/workflows/one.yml"])
        callers = [
            repo("public-caller", private=False, visibility="public"),
            repo("internal-caller", private=False, visibility="internal"),
            repo("private-caller", private=True, visibility="private"),
        ]
        github = MemoryGitHub(self.files())
        with contextlib.redirect_stdout(io.StringIO()):
            results = repin.run_repin(
                org=ORG,
                github=github,
                source_root=self.repo,
                target_sha=self.target,
                version=VERSION,
                bot_login=BOT,
                dry_run=True,
                only=[item["name"] for item in callers],
                repos=[repo(".github", private=True, visibility="private"), *callers],
            )
        by_repo = {result.repo: result for result in results}
        public = by_repo[f"{ORG}/public-caller"]
        self.assertEqual(public.status, "succeeded", public.detail)
        self.assertIn("dry-run would create", public.detail)
        self.assertNotIn("refusing", public.detail)
        self.assertEqual(github.commit_calls, [])
        self.assertEqual(github.create_calls, [])
        self.assertEqual(github.update_calls, [])
        self.assertEqual(github.ref_writes, [])
        for name in ("internal-caller", "private-caller"):
            result = by_repo[f"{ORG}/{name}"]
            self.assertEqual(result.status, "succeeded", result.detail)
            self.assertIn("dry-run would create", result.detail)
            self.assertNotIn("refusing", result.detail)
            self.assertNotIn("private repository .github", result.detail)

    def test_public_print_omits_private_and_internal_names(self):
        def named(name, *, private, visibility):
            item = caller_repo(name)
            item["private"] = private
            item["visibility"] = visibility
            return item

        public_name = "open-caller"
        private_name = "secret-vault"
        internal_name = "staff-only"
        github = MemoryGitHub(self.files())
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            results = repin.run_repin(
                org=ORG,
                github=github,
                source_root=self.repo,
                target_sha=self.target,
                version=VERSION,
                bot_login=BOT,
                dry_run=True,
                only=None,
                repos=[
                    named(public_name, private=False, visibility="public"),
                    named(private_name, private=True, visibility="private"),
                    named(internal_name, private=False, visibility="internal"),
                ],
            )
        printed = buf.getvalue()
        summary = repin.render_summary(results, dry_run=True)
        hidden = {}
        for result in results:
            if not result.public:
                hidden[result.status] = hidden.get(result.status, 0) + 1
        self.assertTrue(hidden)
        self.assertEqual(github.commit_calls, [])
        self.assertEqual(github.create_calls, [])
        self.assertEqual(github.ref_writes, [])
        for label, text in (("print", printed), ("summary", summary)):
            with self.subTest(label=label):
                self.assertIn(public_name, text)
                self.assertNotIn(private_name, text)
                self.assertNotIn(internal_name, text)
                self.assertIn("private repositories:", text)
                for status, count in hidden.items():
                    self.assertIn(f"{status}={count}", text)


class PublicTextTest(unittest.TestCase):
    def test_rendered_text_has_no_linear_id_and_checker_flags_private_names(self):
        title = repin.render_pr_title(VERSION)
        body = repin.render_pr_body(VERSION, LOW, ["ci.yml", "release.yml"])
        message = repin.render_commit_message(VERSION, LOW, ["ci.yml"])
        for label, text in (("title", title), ("body", body), ("commit", message)):
            with self.subTest(label=label):
                self.assertIsNone(LINEAR.search(text), text)
                self.assertIsNone(repin.public_text_violation(text, ["secret-repo"]))
        self.assertIn("public-workflows", title)
        self.assertEqual(
            repin.public_text_violation("see LAB-8464 in the notes", ["secret-repo"]),
            "linear id LAB-8464",
        )
        self.assertEqual(
            repin.public_text_violation("checkout secret-repo now", ["secret-repo"]),
            "private repository secret-repo",
        )
        self.assertIsNone(repin.public_text_violation("repin public-workflows to v1.2.3", ["secret-repo"]))


class TagClassificationTest(unittest.TestCase):
    def setUp(self):
        self.tmp, self.repo = init_repo()
        self.addCleanup(self.tmp.cleanup)
        self.first = commit_files(self.repo, {".github/workflows/ci.yml": "one\n"}, "first")
        git(self.repo, "tag", "-a", "v1.0.0", "-m", "v1.0.0")
        self.second = commit_files(self.repo, {".github/workflows/ci.yml": "two\n"}, "second")
        git(self.repo, "tag", "-a", "v2.0.0", "-m", "v2.0.0")
        git(self.repo, "tag", "v1.2.3")

    def test_skips_prerelease_lightweight_and_major_unless_allowed(self):
        with self.assertRaises(repin.TagSkip) as prerelease:
            repin.classify_release(self.repo, "v1.2.3-rc1", allow_major=False, strict=False)
        self.assertIn("prerelease", str(prerelease.exception))

        with self.assertRaises(repin.TagSkip) as lightweight:
            repin.classify_release(self.repo, "v1.2.3", allow_major=False, strict=False)
        self.assertIn("lightweight", str(lightweight.exception))

        with self.assertRaises(repin.TagSkip) as major:
            repin.classify_release(self.repo, "v2.0.0", allow_major=False, strict=False)
        self.assertIn("major bump", str(major.exception))

        release = repin.classify_release(self.repo, "v2.0.0", allow_major=True, strict=False)
        self.assertEqual(str(release.version), "v2.0.0")
        self.assertEqual(release.sha, self.second)

        with self.assertRaises(repin.TagError):
            repin.classify_release(self.repo, "not-a-tag", allow_major=False, strict=True)
        with self.assertRaises(repin.TagSkip):
            repin.classify_release(self.repo, "not-a-tag", allow_major=False, strict=False)

    def test_annotated_tag_off_main_is_skipped(self):
        git(self.repo, "checkout", "-b", "side")
        commit_files(self.repo, {".github/workflows/ci.yml": "side\n"}, "side")
        git(self.repo, "tag", "-a", "v1.0.1", "-m", "v1.0.1")
        git(self.repo, "checkout", "main")
        with self.assertRaises(repin.TagSkip) as caught:
            repin.classify_release(self.repo, "v1.0.1", allow_major=False, strict=False)
        self.assertIn("not contained in main", str(caught.exception))


class SourceGuardTest(unittest.TestCase):
    def test_program_does_not_merge_or_clone_callers(self):
        with open(SCRIPT, encoding="utf-8") as handle:
            source = handle.read()
        self.assertIn("def commit_files", source)
        self.assertIsNone(re.search(r"\bgit\s+clone\b", source))
        self.assertIsNone(re.search(r"\bgh\s+pr\s+merge\b", source))
        self.assertIsNone(re.search(r"\bgh\s+repo\s+clone\b", source))
        self.assertIsNone(re.search(r"/pulls/\{[^}]+\}/merge", source))
        self.assertNotIn("merge_method", source)
        self.assertNotIn("git clone", source)


def main():
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    failed = len(result.failures) + len(result.errors)
    passed = result.testsRun - failed
    print(f"passed={passed} failed={failed}")
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
