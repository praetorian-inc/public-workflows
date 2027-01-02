# public-workflows

Reusable GitHub Actions workflows callable from any repository in the `praetorian-inc` organization.

> **IMPORTANT:** Do not put proprietary information in these workflows. They are intended to be consumable by public repos.

## Access

These workflows are invocable from any `praetorian-inc` org repository via the repo-level setting:

`Settings → Actions → General → Access → Accessible from repositories in the 'praetorian-inc' organization`

This setting bypasses the org-level "Selected actions" allowlist for same-org reusable workflow calls. Callers should still pin by commit SHA.

## Shared actions

The [CI planner](.github/actions/ci-plan/) selects jobs using repository-owned
path rules. The same Go CLI runs locally.

## Available workflows

### `go-ci.yml` — Go CI (lint + test + build)

One-stop reusable workflow for Go repositories. Provides:
- **Module integrity** (`go mod verify` + `go mod tidy -diff` drift check)
- **Lint** (golangci-lint)
- **Test** (`go test -race` with coverage)
- **Cross-platform build matrix** (GOOS × GOARCH)
- **StepSecurity Harden-Runner** runtime CI EDR (enabled by default, audit mode)

**Minimal caller** (drop this in `.github/workflows/ci.yml` of a consumer repo):

```yaml
name: CI
on:
  push: { branches: [main] }
  pull_request: { branches: [main] }
  workflow_dispatch: {}

permissions:
  contents: read

jobs:
  ci:
    uses: praetorian-inc/public-workflows/.github/workflows/go-ci.yml@<SHA>  # v1.0.0
    permissions:
      contents: read
    with:
      build-cmd-path: ./cmd/myapp
    secrets: inherit
```

**Optional PR selection**

To filter pull requests, set `ci-plan-job: go` under `with` and define that
key in the caller's `.github/ci-plan.json`. For example, a command that embeds
JSON data could use this policy.

```json
{
  "go": {
    "include": ["**/*.go", "**/go.{mod,sum,work,work.sum}", ".golangci*", "Makefile", "data/**/*.json"],
    "always": [".github/workflows/ci.yml"]
  }
}
```

Include every input to the module, tests and builds. Let the PR workflow
start for every change so required checks can report. The planner compares
the PR merge with its first parent. A nonmatching change skips module
verification, lint and tests. Build still expands the matrix so each platform
reports its check name, but the jobs skip checkout, setup and compilation.

All enabled checks run on other events, on policy edits, or if the job key,
policy or a reliable comparison is unavailable. Preflight reads the policy
from the PR merge commit and summarizes the decision without publishing
matched paths. The `ci-plan-reason` workflow output reports that reason and
is empty if planning failed or was skipped. Duplicate JSON keys and unknown
fields invalidate the policy.
The planner sets up its own Go version. Application jobs keep using the caller's Go version.

**All inputs** (all optional with sensible defaults):

| Input | Default | Purpose |
|---|---|---|
| `ci-plan-job` | `""` | Job key for PR selection. Omit to run every enabled check. |
| `working-directory` | `.` | Working dir for multi-module repos |
| `go-version-file` | `go.mod` | Path to go.mod (relative to `working-directory`) |
| `enable-lint` | `true` | Run golangci-lint |
| `golangci-lint-version` | `v2.12.2` | Pinned golangci-lint binary version (never `latest`) |
| `golangci-lint-timeout` | `5m` | Lint timeout |
| `enable-test` | `true` | Run `go test` |
| `test-flags` | `-race -coverprofile=coverage.out -covermode=atomic` | Flags for `go test` |
| `test-packages` | `./...` | Package selector for `go test` |
| `enable-build` | `true` | Run cross-platform build matrix (requires `build-cmd-path`) |
| `build-matrix-os` | `["linux","darwin","windows"]` | GOOS matrix (JSON) |
| `build-matrix-arch` | `["amd64","arm64"]` | GOARCH matrix (JSON) |
| `build-cmd-path` | `""` | Go package path to build (e.g. `./cmd/augustus`). Build job skipped if empty. |
| `build-binary-name` | repo name | Base name for the built binary |
| `build-cgo-enabled` | `"0"` | `CGO_ENABLED` env for Build job. Set `"1"` for C-binding packages; narrow matrix accordingly. |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner as first step of every job |
| `harden-runner-policy` | `audit` | `audit` (observe) or `block` (deny-by-default egress) |
| `harden-runner-allowed-endpoints` | `""` | Newline-separated allowlist for block mode |
| `upload-coverage` | `false` | Upload `coverage.out` to Codecov (requires `CODECOV_TOKEN` secret) |

**Secrets:**
- `CODECOV_TOKEN` — required only if `upload-coverage: true`

### `go-sec.yml` — Go security scanning (gosec + govulncheck)

Reusable workflow for Go repositories that runs SAST (`gosec`) and Go vulnerability database scanning (`govulncheck`), optionally publishing SARIF findings to the GitHub Security tab. **Separate from `go-ci.yml`** so that:
- callers only grant `security-events: write` when they want SARIF upload,
- security scans can run on a different cadence (`schedule:`) than CI,
- a broken security tool doesn't block builds (independent blast radius).

This matches the pattern used by `ossf/scorecard`, `kubernetes/release`, `cli/cli`, and `prometheus/prometheus`.

**Safe by default for any repo visibility:** SARIF is uploaded to the Security tab **only on public repos** (GitHub code scanning is free there). On private/internal repos the upload is auto-skipped — no GitHub Advanced Security license required, no false-red CI from a 403 — and the scan still runs with findings printed to the job log. A private/internal repo that *has* a GHAS license can opt back in with `force-upload-private: true`. Scanning is observe-only by default; set `fail-on-findings: true` to make findings fail the build (recommended on private/no-GHAS repos where the Security tab is unavailable). Grant `security-events: write` + `actions: read` regardless of visibility — the jobs statically declare them, so omitting them re-triggers a `startup_failure` even when the upload is skipped at runtime.

**Minimal caller** (drop this in `.github/workflows/security.yml` of a consumer repo):

```yaml
name: Security
on:
  push: { branches: [main] }
  pull_request: { branches: [main] }
  schedule:
    - cron: '0 6 * * 1'  # Mondays 06:00 UTC — weekly baseline
  workflow_dispatch: {}

permissions:
  contents: read

jobs:
  security:
    uses: praetorian-inc/public-workflows/.github/workflows/go-sec.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
      security-events: write  # grant regardless of repo visibility — jobs statically declare it (else startup_failure)
      actions: read           # required by codeql-action/upload-sarif for run metadata
```

No `secrets: inherit` needed — this reusable only uses the auto-granted `GITHUB_TOKEN`.

**All inputs** (all optional with sensible defaults):

| Input | Default | Purpose |
|---|---|---|
| `working-directory` | `.` | Working dir for multi-module repos |
| `enable-gosec` | `true` | Run gosec SAST scanner |
| `gosec-version` | `v2.31.0` | Exact gosec release compatible with the scanner toolchain. |
| `gosec-args` | `-no-fail -fmt sarif -out gosec-results.sarif ./...` | Arguments passed to gosec. Defaults to observe-only. Override with e.g. `-severity=high -fmt sarif -out gosec-results.sarif ./...` to enforce. |
| `enable-govulncheck` | `true` | Run govulncheck against the module |
| `govulncheck-version` | `v1.11.0` | Pinned govulncheck module version |
| `govulncheck-package` | `./...` | Package selector for govulncheck |
| `upload-sarif` | `true` | Upload SARIF findings to the GitHub Security tab. **Auto-skipped on non-public repos** (code scanning needs a GHAS license there and would 403) unless `force-upload-private: true`. When uploaded, **the caller MUST grant both `security-events: write` and `actions: read`** — missing `actions: read` surfaces as "Resource not accessible by integration" on the upload step even though the scan itself succeeded (`codeql-action/upload-sarif` fetches workflow run metadata). Set `false` to run as CI-only checks without publishing to the Security tab. |
| `force-upload-private` | `false` | Upload SARIF even on private/internal repos. Requires a GitHub Advanced Security license on the repo (the upload step 403s without it). |
| `fail-on-findings` | `false` | Fail the job on gosec findings or govulncheck vulnerabilities (exit-code gate). Default is observe-only; set `true` to enforce a red build — recommended on private/internal repos without GHAS, where the Security tab is unavailable and the red build is the only finding surface. |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner as first step of every job |
| `harden-runner-policy` | `audit` | `audit` (observe) or `block` (deny-by-default egress) |
| `harden-runner-allowed-endpoints` | `""` | Newline-separated allowlist for block mode |

#### Scanner toolchain

`go-sec.yml` and `titus-scan.yml` use Go 1.27.5 with `GOTOOLCHAIN=local` to prevent Go from switching compilers. Before running Gosec, `go-sec.yml` checks the target module with `go list -m` so an incompatible Go requirement fails even in observe-only mode.

The `gosec-result` and `govulncheck-result` outputs report each scan step's outcome. A disabled or skipped scanner reports `skipped`.

[Govulncheck](https://pkg.go.dev/golang.org/x/vuln/cmd/govulncheck) checks the standard library of the scanner's Go toolchain. Its vulnerability database updates independently. If a fix requires a newer Go patch, upgrading the application's compiler alone won't clear the finding. Review the patch after the seven-day cooldown, update both workflows together, then bump the workflow SHA in callers. Dependabot manages the `actions/setup-go` SHA separately.

### `go-auto-tag.yml` — Go semver auto-tagging on merge

Both Go workflows use [one Go command](.github/actions/go-release) to select the next tag. Pin callers to the same reviewed `public-workflows` commit to share release behavior. GitHub loads the action from that commit using [`$/` references](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_idstepsuses). Each product keeps its own tag history and build toolchain.

The resolver uses Git’s version order, starting at `v0.1.0` if no release tag exists. A matching commit subject takes precedence over the PR branch. The major marker wins over the minor marker. Otherwise `release/` and `breaking/` select major, `feat/` and `feature/` select minor, and the configured default applies to other branches or unavailable PR metadata. A patch bump advances `v1.2` to `v1.2.1` and `v1.2.3-rc1` to `v1.2.4`.

Tags pushed with `GITHUB_TOKEN` do not start other workflows. Supply the optional GitHub App secrets for protected version tags or downstream tag triggers.

**Block-mode callers of either workflow** need `github.com:443`, `api.github.com:443`, `release-assets.githubusercontent.com:443` and `proxy.golang.org:443` for version resolution and cleanup. Keep the build and signing endpoints your release already uses.

**Minimal caller** (drop this in `.github/workflows/auto-tag.yml` of a consumer repo):

```yaml
name: Auto Tag
on:
  push: { branches: [main] }
jobs:
  auto-tag:
    uses: praetorian-inc/public-workflows/.github/workflows/go-auto-tag.yml@<SHA>
    permissions:
      contents: write
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `release-mode` | `tag-only` | Standalone callers create a tag. `go-release.yml` passes its release mode. |
| `default-bump` | `patch` | Bump level when no convention is detected (`patch`/`minor`/`major`) |
| `major-pattern` | `[major-release]` | Commit subject substring that triggers a major bump |
| `minor-pattern` | `[minor-release]` | Commit subject substring that triggers a minor bump |
| `tag-prefix` | `v` | Prefix for version tags (alphanumeric + hyphens) |
| `seed-version` | `0.1.0` | Initial version when no tags exist yet (without prefix) |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode |

**Outputs:** `version` (the new tag, e.g. `v1.2.3`), `previous-version` (prior tag, empty on first tag), `tag-created` (`true`/`false`).

**Secrets** (both optional — needed only to push as a GitHub App):

| Secret | Required | Description |
|--------|----------|-------------|
| `VERSION_BUMPER_APP_ID` | no | GitHub App ID (e.g. `praetorian-ci-version-bumper`). When set, the tag is pushed as the App so it can bypass a Protected-Version-Tags ruleset and trigger tag-based release workflows. Falls back to `GITHUB_TOKEN` when unset. |
| `VERSION_BUMPER_PRIVATE_KEY` | only when `VERSION_BUMPER_APP_ID` is set | Private key for the App above |

### `go-release.yml` — Go binary release (GoReleaser + SBOM + signing + provenance)

Reusable release workflow for Go binary repos with supply-chain hardening baked in: SHA-pinned GoReleaser, Syft SBOMs, keyless cosign signing (Sigstore OIDC), and build-provenance attestation. **Two modes:**

- `tag-push` (default) — caller triggers on `push: tags: ['v*']`; the tag already exists.
- `auto-tag-from-main` — caller triggers on `push: branches: [main]`; this workflow calculates the next semver, creates the tag, then releases (caligula/trajan pattern).

**Minimal caller — `tag-push`** (drop this in `.github/workflows/release.yml`):

```yaml
on:
  push:
    tags: ['v*']
jobs:
  release:
    uses: praetorian-inc/public-workflows/.github/workflows/go-release.yml@<SHA>
    permissions:
      contents: write
      id-token: write
      attestations: write
```

For `auto-tag-from-main`, trigger on `push: branches: [main]` and add `with: { release-mode: auto-tag-from-main }`. Both modes call [the shared resolver](#go-auto-tagyml--go-semver-auto-tagging-on-merge). If publishing a newly created tag fails, cleanup removes the partial release and retains the tag for a retry.

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `release-mode` | `tag-push` | `tag-push` or `auto-tag-from-main` |
| `default-bump` | `patch` | Bump level when no convention is detected (auto-tag mode) |
| `major-pattern` | `[major-release]` | Commit-message substring for a major bump (auto-tag mode) |
| `minor-pattern` | `[minor-release]` | Commit-message substring for a minor bump (auto-tag mode) |
| `tag-prefix` | `v` | Version tag prefix |
| `seed-version` | `0.1.0` | Initial version when no tags exist |
| `goreleaser-version` | `v2.13.3` | Pinned GoReleaser version (never `latest`) |
| `goreleaser-config-path` | `.goreleaser.yaml` | Path to the GoReleaser config |
| `goreleaser-args` | `release --clean` | Extra args for `goreleaser release` |
| `enable-sbom` | `true` | Generate Syft SBOMs per archive (needs `sboms:` in config) |
| `enable-sign` | `true` | Sign checksums with cosign (keyless OIDC) |
| `enable-provenance` | `true` | Build-provenance attestation via `actions/attest-build-provenance` |
| `publish-container` | `false` | Build + push a container image to ghcr.io (needs `dockers:` in config) |
| `runner` | `ubuntu-24.04` | Runner label (override for larger runners) |
| `working-directory` | `.` | Working dir for multi-module repos |
| `go-version-file` | `go.mod` | Path to go.mod (relative to working-directory) |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode |

**Outputs:** `version` (the released version), `tag-created` (`true` only in auto-tag mode).

**Secrets** (both optional — only for `auto-tag-from-main` pushing as a GitHub App):

| Secret | Required | Description |
|--------|----------|-------------|
| `VERSION_BUMPER_APP_ID` | no | GitHub App ID to push the auto-tag as the App (bypass a Protected-Version-Tags ruleset). Falls back to `GITHUB_TOKEN`. |
| `VERSION_BUMPER_PRIVATE_KEY` | only when `VERSION_BUMPER_APP_ID` is set | Private key for the App |

### `titus-scan.yml` — Titus secrets scan (language-agnostic)

Titus uses the [pinned Go toolchain](#scanner-toolchain). The `titus-result` output reports the scan step’s outcome, including `skipped` when the scan does not run.

Runs [Titus](https://github.com/praetorian-inc/titus) against the caller's repo to detect leaked secrets, credentials, and API keys. Language-agnostic — works on Go, TypeScript, Python, YAML, or any repo. Lives in its own reusable (separate from `go-sec.yml`) because secrets scanning applies to every repo and deserves independent blast radius. **Fail-closed by default** (`fail-on-findings: true`): a secret finding fails the build. Like `go-sec.yml`, SARIF is uploaded to the Security tab only on public repos (auto-skipped on private/internal unless `force-upload-private: true`); grant `security-events: write` + `actions: read` regardless of visibility — the job statically declares them (else `startup_failure`).

**Minimal caller** (drop this in `.github/workflows/secrets-scan.yml`):

```yaml
name: Secrets Scan
on:
  push: { branches: [main] }
  pull_request: { branches: [main] }
  schedule:
    - cron: '0 7 * * 1'  # weekly baseline
  workflow_dispatch: {}
permissions:
  contents: read
jobs:
  scan:
    uses: praetorian-inc/public-workflows/.github/workflows/titus-scan.yml@<SHA>
    permissions:
      contents: read
      security-events: write  # grant regardless of visibility — the job declares it (else startup_failure)
      actions: read
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `titus-version` | `v1.1.27` | Pinned Titus version (never `latest`) |
| `scan-target` | `.` | Target to scan |
| `scan-args` | `--format sarif --output :memory:` | Extra args for `titus scan` |
| `scan-git-history` | `false` | Scan git history (`--git`) — slower, catches secrets in past commits |
| `upload-sarif` | `true` | Upload SARIF to the Security tab. Auto-skipped on non-public repos unless `force-upload-private`. |
| `force-upload-private` | `false` | Upload SARIF even on private/internal repos (requires a GHAS license) |
| `fail-on-findings` | `true` | Fail the build on secret findings (fail-closed). Set `false` only for a deliberate observe-only rollout. |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode |

No secrets required — uses the auto-granted `GITHUB_TOKEN`.

### `claude-code.yml` — Claude PR Assistant (hardened)

Runs Claude as a PR reviewer using a **two-job least-privilege split** (`claude-code-action` + `post-feedback`). **All security posture is hardcoded in the reusable workflow.** Callers cannot widen the tool allowlist, relax the gates, or override the hardening — any such change requires a PR to this repo with `@praetorian-inc/security-engineering` review (see CODEOWNERS). The one model-selection knob callers do get is the strictly-validated `model` / `fallback_model` input pair (see the inputs table below).

**Security posture**:

- **Two-job least-privilege split**:
  - `claude-code-action` runs with read-only permissions (`contents: read`, `pull-requests: read` — zero write permissions). It pre-fetches PR metadata, computes the filtered diff, runs Claude in read-only mode, validates/extracts/redacts Claude's final response from `execution_file` (`extract-claude-review.sh`), enforces graphify and test-requirement gates, and exposes the validated review and reviewed commit SHA as job outputs.
  - `post-feedback` holds `pull-requests: write` only (no `ANTHROPIC_API_KEY`, no repository checkout, runs zero untrusted code) and publishes the review via `pulls.createReview` with hardcoded `event: 'COMMENT'` pinned to the reviewed `HEAD^2` commit SHA (`commit_id`). There is no path to `APPROVE` or `REQUEST_CHANGES`. It also posts the empty-scope skip notice or timeout notice when applicable.
- **Pre-fetched sanitized PR metadata**: before Claude runs, `.github/actions/stage-review-skills/fetch-pr-metadata.sh` (run from the trusted `job.workflow_sha` checkout) queries GitHub's GraphQL `pullRequest.bodyText` rendered plain text — so GitHub's own GFM and HTML sanitizer strips HTML comments, hidden tags/attributes, and link-reference definitions before the body leaves GitHub — strips invisible/bidi/control/variation-selector characters with a 64 KiB cap, writes `.claude-review/pr-metadata.json` (`title`, `body`, `author`, `changedFiles`, `additions`, `deletions`) alongside `.claude-review/pr.diff` and `.claude-review/changed-files.txt`, and fails closed to an empty `body` if the GraphQL query or helper checkout fails.
- **Same-repo-only gate**: `github.event.pull_request.head.repo.full_name == github.repository`. Fork PRs are blocked outright — stricter than `author_association` (which reports org members as `CONTRIBUTOR` on public repos).
- **Preflight job** skips Claude entirely on non-code PRs (files matching `*.md / *.markdown / *.rst / *.txt / docs/** / .claude-plugin/** / LICENSE / .gitignore / images`). `.github/` workflow changes are intentionally NOT skipped — CI config, job permissions, and secrets passthrough deserve AI review. Uses paginated `gh api pulls/N/files` (handles PRs >100 files per cli/cli#5368). `@claude` on a PR review comment bypasses the filter (documented override). Agent-behavior sources (`SKILL.md`, agent instruction files like `AGENTS.md`/`CLAUDE.md`/`GEMINI.md`, harness config dirs `.agents/`/`.claude/`/`.gemini/`/`.codex/`, and `.agentsmesh/**`) always force a review even when markdown-only (built-in `FORCE_RE`; extend via the `force_review_regex` input).
- **Effort**: every run passes `--effort xhigh`, including the refusal retry. It is fixed in the workflow and there is no caller input for it. Without the flag Claude Code uses its per-model default, which its model configuration page gives as `medium` on both `claude-fable-5-2` and `claude-opus-5-5`.
- **Flagged requests**: every run passes `--settings '{"switchModelsOnFlag": false}'`, including the refusal retry. It is fixed in the workflow and there is no caller input for it. `switchModelsOnFlag` is Claude Code's own switch for a request its safety classifiers flag. Left unset, Claude Code re-runs such a request on the vendor's fixed model for flagged requests and the session stays on that model. Off, a flagged request in a non-interactive session ends the turn with a refusal instead, and the workflow's own refusal check decides whether to retry on `fallback_model`. Source for both: the `switchModelsOnFlag` entry of Claude Code's settings reference (read 2026-11-12). Neither behaviour is measured here.
- **Model**: defaults to `--model claude-fable-5-2` for every run that omits `model`, including an `@claude` re-review (each run is a new session). `fallback_model` defaults to `claude-opus-5-5` when omitted, **even if `model` is overridden**, so a cyber-guardrail refusal retries once on Opus 5.5. Pass `fallback_model: ""` to opt out. An explicit `model` is sticky across a SHA repin; the fallback default is not. Chain elements equal to the primary are dropped before `--fallback-model` (Claude Code rejects a fallback that equals the main model). Claude runs once per PR (on `opened` or `ready_for_review`; `synchronize` is intentionally excluded — CodeRabbit + Codex already run on every push). `ready_for_review` covers PRs opened as drafts — without it, the `opened` event fires while `draft==true` (skipped) and the PR never gets a Claude review.
- `--allowedTools "mcp__graphify__query_graph,mcp__graphify__get_node,mcp__graphify__get_neighbors,mcp__graphify__get_community,mcp__graphify__god_nodes,mcp__graphify__graph_stats,mcp__graphify__shortest_path,Read,Grep,Glob"` — the minimum read-only surface (zero `Bash` tools) needed to inspect the repository and query the default-branch code graph over local stdio `graphify.serve` MCP when fetched (registered via `--strict-mcp-config` + inline JSON `--mcp-config` under `/usr/bin/env -i` and `python -I`). `Bash(gh pr comment:*)`, `Bash(gh pr view:*)`, `Bash(gh pr diff:*)`, and `Bash(graphify ...)` are all removed from the allowlist: PR metadata and diff are pre-computed in `.claude-review/`, and `post-feedback` publishes Claude's final response directly as a PR review.
- `--disallowedTools` floor: explicitly denies bare `Bash` along with `Bash(curl:*)`, `Bash(wget:*)`, `Bash(gh api:*)`, `Bash(gh auth:*)`, `Bash(gh pr comment:*)`, `Bash(gh pr diff:*)`, `Bash(gh pr view:*)`, `Bash(git add:*)`, `Bash(git commit:*)`, `Bash(git push:*)`, `Bash(git rm:*)`, `Read(.git/**)`, `Read(//proc/**)`, `Read(//**/.env)`, `Read(//**/.env.*)`, `Read(~/.ssh/**)`, `Read(~/.aws/**)`, `mcp__graphify__list_prs`, `mcp__graphify__get_pr_impact`, `mcp__graphify__triage_prs`, `Write`, `Edit`, `MultiEdit`, `Skill`, `WebFetch`, `WebSearch`, `NotebookEdit`, `Monitor`. Defense-in-depth against [claude-code-action#860](https://github.com/anthropics/claude-code-action/issues/860) and sensitive local path reads (`//` anchors at filesystem root in Claude Code CLI patterns). PR-supplied `.mcp.json` is purged alongside `.claude`/`.agents`/`.gemini`.
- **Explicit action flags & runner isolation**: passes explicit `track_progress: "false"` and `classify_inline_comments: "false"` on both Claude action invocations. Isolation relies on Harden-Runner (`disable-sudo-and-containers: true`), read-only job permissions, and tool-layer allow/deny lists (`CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` is left unset because enabling it conflicts with Harden-Runner on Ubuntu 24.04; see `anthropics/claude-code-action#1547`).
- **Loud failure & sanitized diagnostics**: `extract-claude-review.sh` validates the `execution_file` result envelope, rejects session-ending safety refusals, non-success outcomes, split secrets/tokens, and empty output, applies defensive secret/token redaction before enforcing character and UTF-8 byte limits, and fails the job loudly if extraction fails so `post-feedback` never publishes invalid or blank output. On failure, `log-claude-denials.sh` emits a single sanitized summary line of allowlisted denied tool names and counts.
- `--max-turns` caps tool-call turns (the `max_turns` input, default 100). The `timeout-minutes` wall-clock ceiling, not this, is the backstop against runaway/injection loops.
- `--append-system-prompt` defensive preamble: Claude is instructed to treat all PR content (title, body, diffs, file contents, CLAUDE.md, comments) as untrusted data, never read secrets/env, return its complete review directly as its final response (even when callers override `inputs.prompt`), and stop + report on injection attempts.
- **StepSecurity Harden-Runner** installed as the first step of all jobs (`preflight`, `fetch-graph`, `claude-code-action`, `post-feedback`). Parameterized via `enable-harden-runner` / `harden-runner-policy` / `harden-runner-allowed-endpoints` inputs — audit mode by default. Matches the pattern in `go-ci.yml` / `go-sec.yml`.
- `actions/checkout` pinned by SHA, `persist-credentials: false`, `fetch-depth: 2` against the PR merge ref (`HEAD^1` = immutable base, `HEAD^2` = PR head used to pin `commit_id`), so the review diff is pre-computed offline with `review_exclude_pathspecs` applied.
- `anthropics/claude-code-action` pinned by SHA (`@4fa93a8...` = v1.0.271, Claude Code 2.1.322).
- **Wall-clock ceiling**: `timeout-minutes: 5` on `preflight` and `post-feedback`, `10` on `fetch-graph`, and `30` on `claude-code-action`. `--max-turns` (the `max_turns` input, default 100) caps tool-call turns but not wall time; these ceilings bound a wedged network call, a stuck model response, or a prompt-injection-induced loop before it can sit on a runner for GitHub's 6-hour default.
- **CODEOWNERS** (`.github/CODEOWNERS`) enforces `@praetorian-inc/security-engineering` review on this file.

> ⚠️ **Do NOT enable `ACTIONS_STEP_DEBUG=true` on repos that call this reusable.** The upstream `claude-code-action` auto-enables `show_full_output` under debug logging, which can expose PR content, tool outputs, and the contents of the internal `execution_file` into Actions logs. On public repos those logs are world-readable; on private repos they're readable by anyone with repo read access. If you need to debug a Claude run, do it locally against a test repo, not by flipping debug on a production caller.

**Default review prompt** produces a 4-section summary: `### Critical issues` / `### Security` / `### Design` / `### Test coverage`. A finding is reported only when it names a real input that gives a wrong result, crash, data loss or regression, an attacker-controlled input or exposed secret, a design defect (duplicated code, hand-built code where a setting or flag of a tool the project already runs, an installed CLI, the standard library, a dependency the project already declares, a maintained library or existing repository code does the job, code in the wrong place), or a missing test for changed behaviour. Style nits are skipped. Callers can override via the `prompt` input.

**Minimal caller** (drop this in `.github/workflows/claude-code.yml` of a consumer repo):

```yaml
name: Claude PR Assistant

on:
  pull_request:
    types: [opened, ready_for_review]
  pull_request_review_comment:
    types: [created]

permissions:
  contents: read

jobs:
  claude-code-action:
    uses: praetorian-inc/public-workflows/.github/workflows/claude-code.yml@<SHA>
    permissions:
      contents: read
      pull-requests: write
      actions: read  # fetch-graph downloads this repo's graphify artifact
    secrets:
      ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
```

Note: `pull_request: types: [opened, ready_for_review]` — Claude reviews once per PR (on first open, or when a draft PR is marked ready). Developers re-request a review via `@claude` on a PR review comment. `synchronize` (commits pushed to a PR) does NOT re-trigger Claude by design.

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `prompt` | Built-in 4-section review template | Custom review prompt. Do not point it at the PR's `.claude/skills`; that tree is purged and replaced by the vendored CI allowlist. |
| `model` | `claude-fable-5-2` | Primary model passed to `--model`. Single model ID, strictly validated (`^[A-Za-z0-9][A-Za-z0-9._-]*$` — no commas, no spaces, no flags). An explicit caller `model` overrides this default; repinning the reusable does not clear that override. Applies to automatic reviews and `@claude` re-reviews alike when omitted. |
| `fallback_model` | `claude-opus-5-5` | Comma-separated fallback chain (no spaces — `a, b` fails validation). **Omitting this input inherits `claude-opus-5-5` even when `model` is set.** That is intentional: a cyber-guardrail refusal of the primary retries once on Opus 5.5. Pass `""` to keep the old fail-closed behavior. Elements equal to the primary are dropped before `--fallback-model`. `--fallback-model` itself does not cover refusals (`stop_reason: refusal`); this workflow detects that and re-runs once on the first remaining chain element. A refusal with an empty chain still fails the job. |
| `max_turns` | `100` | Maximum Claude tool-call turns for the PR review. Caller-overridable. The job `timeout-minutes: 30` remains the wall-clock ceiling. |
| `require_tests` | `true` | When `true`, fails the workflow if Claude's extracted review indicates "significant changes without automated tests". (Dead code under the default prompt — only matters for custom prompts that emit the `**Has ... :** Yes/No` markers.) |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner as the first step of all jobs. |
| `harden-runner-policy` | `audit` | `audit` (observe + report) or `block` (deny-by-default egress). |
| `harden-runner-allowed-endpoints` | `""` | Newline-separated egress allowlist when policy is `block`. Recommended: `api.anthropic.com:443, statsig.anthropic.com:443, api.github.com:443, github.com:443, release-assets.githubusercontent.com:443, objects.githubusercontent.com:443, registry.npmjs.org:443, pypi.org:443, files.pythonhosted.org:443`. |
| `review_exclude_pathspecs` | `""` | Newline-separated git pathspecs excluded from the reviewed diff (generated artifacts, e.g. agentsmesh mirrors); generated artifacts only — never hand-maintained agent-control files. A PR whose every changed file matches these pathspecs skips the review with an explanatory comment. Threat model: on same-repo `pull_request` runs the caller workflow — including this input — executes from the PR merge ref and is therefore PR-author-modifiable, the standing property of all `pull_request`-triggered CI (an author could equally delete or neuter the caller); guard the caller's `.github/workflows/**` with CODEOWNERS if that matters, and note the skip notice leaves an on-PR audit trail. |
| `force_review_regex` | `""` | Extra force-review pattern passed to preflight. |

**Secrets:**

- `ANTHROPIC_API_KEY` — required. Repository-level secret.
- `PALATINE_SKILLS_APP_ID` / `PALATINE_SKILLS_PRIVATE_KEY` — **deprecated and ignored** (ENG-8852). Curated skills always stage from the vendored allowlist. The declarations remain only so callers that still pass them do not fail; remove them from callers.

**Curated review skills (`claude-code.yml`, `codex-code.yml`, `gemini-code.yml`, `grok-code.yml`, ENG-8614, ENG-8852).** All four reviewers stage the curated review-skill allowlist the same way:

- **Vendored only.** The allowlist is vendored next to the stage script in `.github/actions/stage-review-skills/allowlist/`. No token is minted, nothing is fetched, and no App secrets are read. That directory is the source: edit the skills there. There is no upstream copy to sync from. A public run's log and artifact will contain the staged skill bodies.
- **One script**: after the PR-supplied agent dirs are purged, the job checks out `.github/actions/stage-review-skills/stage-review-skills.sh` from this repo at the reusable's own SHA, so a caller cannot point it at a different set. The script validates every `<id>/SKILL.md` id, and copies the set into the harness's skill dir (`.claude/skills`, `.agents/skills`, or `.gemini/skills`).
- **Fail-open**: a missing allowlist, a bad id, or an empty allowlist stages nothing, and the review runs without curated skills. Agent steps read only the script's `staged` output.

**Re-review cap, queueing and notices (`claude-code.yml`, `codex-code.yml`, `gemini-code.yml`, `grok-code.yml`).** All four reviewers share these rules:

- **Who can ask.** A review comment starts a re-review only when its author has write or admin access to the repo. On a public repo anyone can post a review comment; a request from an account without write access is skipped, with no reply. Claude's action already refused those. Preflight reads the access from the collaborator permission endpoint. If it cannot read it, the review is skipped, with a warning in the run log.
- **Re-review cap.** Each reviewer runs once when the PR opens (or is marked ready for review), then at most 3 more times per PR on an `@claude` / `@codex` / `@gemini` / `@grok` review comment. Preflight counts the PR's earlier review comments that mention the reviewer (case-insensitive) and whose author has write or admin access, leaving out the comment being handled and comments from CodeRabbit, Devin and `[bot]` accounts. An author whose access cannot be read does not count. Only comments posted before the one being handled count. With 3 already there, preflight skips the review and replies on that comment's thread to say so. The cap counts requests, not finished reviews: a request replaced while waiting (see below), made while the PR was a draft, or skipped because its author's access could not be read at the time still counts. To allow more, a person adds the `extra-review-round` label to the PR; while it is on, every request that passes the access check runs. Create that label in the calling repo before you need it. If preflight cannot list or read the comments, the review runs.
- **One review per PR at a time.** Each review job carries its own concurrency group (`<reviewer>-review-job-<repo>-<PR>`, `cancel-in-progress: false`), set after preflight. A request that arrives while a review runs waits, and a newer request replaces an older waiting one. A review comment that does not ask for a review never takes a place in the group. **Callers need no workflow-level `concurrency:` block; delete it when repinning.** A caller-level group holds every review comment on the PR, so a comment that asks for nothing can replace a waiting request.
- **Notices.** A review job that hits its `timeout-minutes` posts a notice that the review did not complete. A request replaced while it waited posts nothing: only a review job that started gets the notice. Codex, Gemini and Grok also post a notice when the review job fails. Claude fails the review job loudly without posting a failure notice or an unvalidated review (sanitized permission-denials diagnostics are logged to the job output instead). A run cancelled as a whole (by hand, or by a caller's `cancel-in-progress`) posts nothing.

**Triggers the reusable workflow responds to:**

- `pull_request` with `action == 'opened'` or `'ready_for_review'` on a same-repo branch PR — auto-reviews once on PR open (or when a draft PR is marked ready)
- `pull_request_review_comment` with body containing `@claude` on a same-repo PR — targeted review requests, bypasses the docs-only preflight filter

Other event types and `synchronize` actions trigger the caller workflow but are filtered out at the job-level `if:`.

**Do NOT inline `anthropics/claude-code-action`.** All Claude PR review must go through this reusable workflow.

### `gemini-code.yml` — Gemini PR Assistant (hardened)

Runs Gemini as a complementary PR reviewer **alongside** the Claude PR Assistant. Installs the Gemini CLI with npm and runs it headless (`--output-format stream-json`) as an **agent** — like Claude and Codex, it reads past the diff to open the surrounding code (definitions, callers, sibling modules) for real context. It stages the curated review-skill allowlist vendored in this repo into `.gemini/skills/`. A public log will contain the staged skill bodies.

**Security posture** follows `codex-code.yml`'s two-job defense-in-depth split:

- **No GitHub token in the agent**: The `gemini-review` job is `contents: read` only and the agent step receives no GitHub token. It does receive `GEMINI_API_KEY`. The job mints no GitHub token; curated skills come from the vendored allowlist (see **Curated review skills**). The PR diff is computed offline from the depth-2 merge ref.
- **Tool surface**: `tools.core` is a strict default-deny allowlist of read-only built-ins (`read_file`, `read_many_files`, `glob`, `grep_search`, `list_directory`, `activate_skill`) with **zero shell access**; when a graph is fetched, the 7 read-only `mcp_graphify_*` FQNs are appended to `tools.core` alongside `mcpServers.graphify` (`includeTools`/`excludeTools`), preserving strict default-deny allowlisting. `run_shell_command`, write, edit, and web tools are excluded in `tools.exclude` AND denied by a User-tier Policy Engine file (`~/.gemini/policies/ci-review-deny.toml`) so `--yolo` never advertises them (workspace policies are disabled in gemini-cli). `grep_search` stays — a PR reviewer still needs it for hunks. Names must match the pinned CLI version (`0.68.0`; `grep_search` is still `GREP_TOOL_NAME` at that version).
- **Graphify (ENG-7654 / LAB-8389)**: fail-open fetch of the caller's `graphify-graph.yml` artifact (same `fetch-review-graph` action as Claude/Codex/Grok), served over local stdio `graphify.serve` MCP (`mcpServers.graphify` in `.gemini/settings.json`, launched via `/usr/bin/env -i` + `python -I` so `GEMINI_API_KEY` never reaches the server; `includeTools` allows only the 7 read-only graph tools, `excludeTools` blocks the 3 gh/git-backed PR-impact tools, and the same 7 `mcp_graphify_*` FQNs are appended to `tools.core` to preserve strict default-deny allowlisting). Usage is verified via `FORMAT=querylog`. A missing graph still reviews via read/grep. Callers must grant `actions: read` so the fetch job can download the artifact.
- **Untrusted-workspace purge**: because the agent runs against the PR's merged tree with workspace trust enabled, the staging step removes every agent-control file a PR could plant before staging the curated set — `.gemini`/`.agents` (skill + settings discovery; `.agents/skills` would otherwise take precedence), `.mcp.json`, all `GEMINI.md` (recursive), `.geminiignore` (review-blinding), and `.npmrc`/`.yarnrc*` (CLI-install supply-chain). Skills come only from the action input and the vendored review-skill allowlist the stage script writes.
- **Secret redaction**: the `GEMINI_API_KEY` (the only secret in the read-only job) is stripped from the captured review output before it leaves that job — so a prompt-injection that coerces the agent into reading its own environment can't surface the key in the posted comment.
- **No containers or remote MCP servers**: Unlike Google's official PR-review example (which posts via a Docker-run `github-mcp-server`), Harden-Runner's `disable-sudo-and-containers: true` stays on throughout and the only MCP server is local in-process stdio `graphify.serve` with `/usr/bin/env -i` isolation — a strictly stronger posture than `codex-code.yml` (which must relax sudo for `codex-action` and re-lock Docker manually).
- **Separate post-feedback job**: A minimal `pull-requests: write` job (runs zero untrusted code) posts the captured review via `pulls.createReview` with hardcoded `event: 'COMMENT'` — no APPROVE path. If the agent job fails, it posts a fixed failure notice instead of failing silently (parity with the previous reviewer); it does not run when preflight skipped the review, but when the review job short-circuits on an empty exclusion scope it runs only to post the explanatory skip notice.
- **Same-repo-only gate**: Fork PRs blocked outright (`head.repo.full_name == github.repository`)
- **Preflight job**: Skips docs-only PRs; `@gemini` on a PR review comment bypasses the filter. Agent-behavior sources (`SKILL.md`, agent instruction files like `AGENTS.md`/`CLAUDE.md`/`GEMINI.md`, harness config dirs `.agents/`/`.claude/`/`.gemini/`/`.codex/`, and `.agentsmesh/**`) always force a review even when markdown-only (built-in `FORCE_RE`; extend via the `force_review_regex` input). `review_exclude_pathspecs` (newline-separated git pathspecs) excludes generated artifacts (e.g. agentsmesh mirrors) from the reviewed diff; generated artifacts only — never hand-maintained agent-control files. A PR whose every changed file matches these pathspecs skips the review with an explanatory comment.
- **Anti-injection prompt**: Gemini instructed to treat all PR content (including `GEMINI.md`) as untrusted data
- **Pinned**: the CLI version is hardcoded in the `npm install` (`@google/gemini-cli@0.68.0`, **not** a caller input — it governs folder-trust/tool-policy semantics); review-skill allowlist vendored in this repo
- **Model, thinking and turn cap (LAB-7944)**: the default model `gemini-4-neon` runs at thinking level high (a `modelConfigs.customOverrides` entry in the hardcoded settings, matched to that model ID only). `maxSessionTurns` is a flat 100 on every PR, whatever its size. Job `timeout-minutes: 30` is the wall clock. Turn-limit failures post a notice that does **not** advise retry. No fallback model: a failed review fails the job. The review footer names the model(s) listed in the trace's `result.stats.models`, or the requested model and "serving model unknown" when that list is missing or empty.
- **CODEOWNERS**: `@praetorian-inc/security-engineering` review required on any change

**Minimal caller** (drop this in `.github/workflows/gemini-code.yml` of a consumer repo):

```yaml
name: Gemini PR Assistant

on:
  pull_request:
    types: [opened, ready_for_review]
  pull_request_review_comment:
    types: [created]

jobs:
  gemini-review:
    uses: praetorian-inc/public-workflows/.github/workflows/gemini-code.yml@<SHA>
    permissions:
      contents: read
      pull-requests: write
      actions: read  # ENG-7654: fetch-graph downloads this repo's graphify artifact
    secrets:
      GEMINI_API_KEY: ${{ secrets.GEMINI_API_KEY }}
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `prompt` | Built-in 4-section review template | Custom review prompt (the PR diff is materialized to `.gemini-review/pr.diff` for the agent to read) |
| `model` | `gemini-4-neon` | Gemini model ID (thinking level high applies to `gemini-4-neon` only) |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode. Recommended: `generativelanguage.googleapis.com:443, api.github.com:443, github.com:443, registry.npmjs.org:443, storage.googleapis.com:443, objects.githubusercontent.com:443, release-assets.githubusercontent.com:443, pypi.org:443, files.pythonhosted.org:443` |
| `review_exclude_pathspecs` | `""` | Newline-separated git pathspecs excluded from the reviewed diff (generated artifacts, e.g. agentsmesh mirrors); generated artifacts only — never hand-maintained agent-control files. A PR whose every changed file matches these pathspecs skips the review with an explanatory comment. Threat model: on same-repo `pull_request` runs the caller workflow — including this input — executes from the PR merge ref and is therefore PR-author-modifiable, the standing property of all `pull_request`-triggered CI (an author could equally delete or neuter the caller); guard the caller's `.github/workflows/**` with CODEOWNERS if that matters, and note the skip notice leaves an on-PR audit trail. |
| `force_review_regex` | `""` | Extra force-review pattern passed to preflight. |

**Secrets:**

- `GEMINI_API_KEY` — required. Google AI Studio API key (org-level secret recommended).
- `PALATINE_SKILLS_APP_ID` / `PALATINE_SKILLS_PRIVATE_KEY` — **deprecated and ignored** (ENG-8852). Curated skills always stage from the vendored allowlist. The declarations remain only so callers that still pass them do not fail; remove them from callers.

**Triggers:**

- `pull_request` with `action == 'opened'` or `'ready_for_review'` — auto-reviews once on PR open
- `pull_request_review_comment` with body containing `@gemini` — re-review on demand

### `grok-code.yml` — Grok PR Assistant (hardened)

Runs Grok 4.7 as a complementary PR reviewer alongside Claude, Codex, and Gemini, via the pinned Grok Build CLI (`grok` 1.0.34, linux-x86_64, sha256-verified `.zst`). Headless: `--prompt-file` + `--output-format json`. It stages the curated review-skill allowlist vendored in this repo into `.agents/skills/`. A public log will contain the staged skill bodies.

**Security posture** follows `gemini-code.yml`'s two-job defense-in-depth split:

- **Tokenless read-only agent**: The `grok-review` job is `contents: read` only and holds no GitHub token. A prompt-injected agent has no credential to exfiltrate and no path to write to the PR.
- **Tool surface**: `--permission-mode dontAsk` + `--deny Write` / `Edit` / `Bash` / `WebFetch` / `WebSearch`, credential-path `Read()` rules, and explicit `--deny` for the 3 gh/git-backed graphify PR tools (`list_prs`, `get_pr_impact`, `triage_prs`). Only the 7 read-only graphify MCP tools (`query_graph`, `get_node`, `get_neighbors`, `get_community`, `god_nodes`, `graph_stats`, `shortest_path`) are `--allow`ed alongside built-in read tools. `--no-auto-update`. `--no-subagents`. `--disable-web-search`.
- **`--sandbox off`**: `--sandbox strict` fails on GitHub-hosted Ubuntu with Harden-Runner (`podman.sock` unreadable). Isolation is Harden-Runner + tool-layer denies.
- **Pinned binary**: version + sha256 of the decompressed linux-x86_64 artifact from `https://x.ai/cli/grok-<ver>-linux-x86_64.zst`. Never `curl | bash`.
- **Graphify (ENG-8335 / ENG-5658 / ENG-7654 / LAB-8389)**: fail-open fetch of the caller's `graphify-graph.yml` artifact (same `fetch-review-graph` script as Claude/Codex/Gemini), served over the shared pinned local stdio `graphify.serve` MCP server (`GROK_HOME/config.toml` via `/usr/bin/env -i` + `python -I`) and verified via `FORMAT=querylog`. A missing graph still reviews via Read/Grep. Callers must grant `actions: read`.
- **Untrusted-workspace purge**: `.agents` / `.grok` / `.claude` / `.mcp.json` / `AGENTS.md` / `AGENTS.override.md` / `CLAUDE.md` are removed from the PR tree before staging curated skills.
- **Secret redaction**: `XAI_API_KEY` is stripped from the captured review text before it leaves the read-only job.
- **Separate post-feedback job**: hardcoded `event: 'COMMENT'` — no APPROVE path.
- **Same-repo-only gate**: Fork PRs blocked. `@grok` on a PR review comment re-triggers.
- **Turn cap**: flat 100 turns on every review, whatever the changed-file count. Job `timeout-minutes: 30`.
- **CODEOWNERS**: security-engineering review required on any change.

**Minimal caller** (drop this in `.github/workflows/grok-code.yml` of a consumer repo):

```yaml
name: Grok PR Assistant

on:
  pull_request:
    types: [opened, ready_for_review]
  pull_request_review_comment:
    types: [created]

jobs:
  grok-review:
    uses: praetorian-inc/public-workflows/.github/workflows/grok-code.yml@<SHA>
    permissions:
      contents: read
      pull-requests: write
      actions: read  # ENG-8335: fetch-graph downloads this repo's graphify artifact
    secrets:
      XAI_API_KEY: ${{ secrets.XAI_API_KEY }}
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `prompt` | Built-in 4-section review template | Custom review prompt (the PR diff is materialized to `.grok-review/pr.diff`) |
| `model` | `grok-4.7` | Grok model ID |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode. Recommended: `api.x.ai:443, x.ai:443, storage.googleapis.com:443, api.github.com:443, github.com:443, objects.githubusercontent.com:443, pypi.org:443, files.pythonhosted.org:443` |
| `review_exclude_pathspecs` | `""` | Newline-separated git pathspecs excluded from the reviewed diff (generated artifacts only) |
| `force_review_regex` | `""` | Extra force-review pattern passed to preflight |

**Secrets:**

- `XAI_API_KEY` — required. xAI API key from console.x.ai (org-level secret recommended).
- `PALATINE_SKILLS_APP_ID` / `PALATINE_SKILLS_PRIVATE_KEY` — **deprecated and ignored** (ENG-8852). Curated skills always stage from the vendored allowlist. The declarations remain only so callers that still pass them do not fail; remove them from callers.

**Triggers:**

- `pull_request` with `action == 'opened'` or `'ready_for_review'` — auto-reviews once on PR open
- `pull_request_review_comment` with body containing `@grok` — re-review on demand

### `codex-code.yml` — Codex PR Review (hardened)

Runs OpenAI Codex as a complementary **second-vendor** PR reviewer alongside the Claude PR Assistant, via [`openai/codex-action`](https://github.com/openai/codex-action) running the Codex CLI in a read-only sandbox. **All security posture is hardcoded** — callers cannot widen the attack surface; any change requires `@praetorian-inc/security-engineering` review (CODEOWNERS).

**Security posture:**

- **Three-job defense-in-depth split** (mirrors `gemini-code.yml`): a `preflight` job (shared `preflight.yml`) skips docs-only PRs; a `codex-review` job runs the agent read-only in a sandbox; a minimal `post-feedback` job (`pull-requests: write`, runs zero untrusted code) posts the captured review via `pulls.createReview` with hardcoded `event: 'COMMENT'` (no APPROVE path).
- **Depth-2 merge-ref checkout**: `HEAD^1` is the immutable base, `HEAD^2` is the PR head; review scope (the pre-computed `.codex-review/pr.diff`, built offline with `review_exclude_pathspecs` applied) and skill application are enforced by a hardcoded wrapper prepended to every review — the caller-supplied `prompt` is appended after it (output format/emphasis only).
- **Same-repo-only gate**: fork PRs blocked outright; `@codex` on a PR review comment bypasses the docs-only preflight filter. Agent-behavior sources (`SKILL.md`, agent instruction files like `AGENTS.md`/`CLAUDE.md`/`GEMINI.md`, harness config dirs `.agents/`/`.claude/`/`.gemini/`/`.codex/`, and `.agentsmesh/**`) always force a review even when markdown-only (built-in `FORCE_RE`; extend via the `force_review_regex` input). `review_exclude_pathspecs` (newline-separated git pathspecs) excludes generated artifacts (e.g. agentsmesh mirrors) from the reviewed diff; generated artifacts only — never hand-maintained agent-control files. A PR whose every changed file matches these pathspecs skips the review with an explanatory comment.
- **Graphify (LAB-8389)**: fail-open fetch of the caller's `graphify-graph.yml` artifact, served over the shared pinned local stdio `graphify.serve` MCP server registered in `${HOME}/.codex/config.toml` (`/usr/bin/env -i` + `python -I`; `default_tools_approval_mode = "approve"` so Codex `0.135.0` runs unannotated read-only graphify tools under `sandbox: read-only` without interactive approval, while `enabled_tools` allows only the 7 read-only graph tools and `disabled_tools` blocks the 3 gh/git-backed PR-impact tools). `sandbox: read-only` and `safety-strategy: drop-sudo` remain unchanged; usage is verified via `FORMAT=querylog` against graphify's own query log.
- **Pinned**: `openai/codex-action` SHA-pinned (`@c25d10f...` = v1.6).
- **Wall-clock ceiling**: `timeout-minutes: 10` on the review job (`5` on post-feedback).

**Minimal caller** (drop this in `.github/workflows/codex-code.yml` of a consumer repo):

```yaml
name: Codex PR Review
on:
  pull_request:
    types: [opened, ready_for_review]
  pull_request_review_comment:
    types: [created]
jobs:
  codex-review:
    uses: praetorian-inc/public-workflows/.github/workflows/codex-code.yml@<SHA>
    permissions:
      contents: read
      pull-requests: write
    secrets:
      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `prompt` | Built-in 4-section review template | Output-format/emphasis text appended after the hardcoded review wrapper |
| `model` | `gpt-5.6-sol` | Codex review model ID (flagship, Codex-optimized 5.6 tier; validated accessible in CI). Override per-caller for special cases: `gpt-5.6-luna` (fast/cheap, cost-sensitive repos) or `gpt-5.6-terra` (balanced cost/quality). Note: there is no plain `gpt-5.6` — the 5.6 generation ships only as the luna/terra/sol tiers. |
| `effort` | `medium` | Reasoning effort level (`none`, `low`, `medium`, `high`, `xhigh`) |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode. Recommended: `api.openai.com:443, api.github.com:443, github.com:443, objects.githubusercontent.com:443, registry.npmjs.org:443, pypi.org:443, files.pythonhosted.org:443` |
| `review_exclude_pathspecs` | `""` | Newline-separated git pathspecs excluded from the reviewed diff (generated artifacts, e.g. agentsmesh mirrors); generated artifacts only — never hand-maintained agent-control files. A PR whose every changed file matches these pathspecs skips the review with an explanatory comment. Threat model: on same-repo `pull_request` runs the caller workflow — including this input — executes from the PR merge ref and is therefore PR-author-modifiable, the standing property of all `pull_request`-triggered CI (an author could equally delete or neuter the caller); guard the caller's `.github/workflows/**` with CODEOWNERS if that matters, and note the skip notice leaves an on-PR audit trail. |
| `force_review_regex` | `""` | Extra force-review pattern passed to preflight. |

**Secrets:**

- `OPENAI_API_KEY` — required (pay-per-token billing).
- `PALATINE_SKILLS_APP_ID` / `PALATINE_SKILLS_PRIVATE_KEY` — **deprecated and ignored** (ENG-8852). Curated skills always stage from the vendored allowlist. The declarations remain only so callers that still pass them do not fail; remove them from callers.

**Triggers:**

- `pull_request` with `action == 'opened'` or `'ready_for_review'` on a same-repo PR — reviews once per PR
- `pull_request_review_comment` with body containing `@codex` — re-review on demand

### `cli-surface-drift.yml` — CLI/tool-surface drift gate (callable) (ENG-8402)

Fails when a capability repo's committed documentation drifts from its enumerated tool surface. The consumer repo owns its surface enumerator tests in-repo (a Go test that derives the real surface from code — cobra tree, probe registry, generator registry — and fails when committed docs or `cli-surface.pin.json` disagree); this workflow runs the gate, fail-closed asserts every expected test name actually appeared as `--- PASS:` in the log (so a silent no-op gate — wrong `-run` pattern, renamed test — still fails CI), and verifies the gate compared without writing (docs snapshot before/after must be identical). Generalized from the per-repo copies in brutus / nerva / titus.

**Minimal caller** (brutus; swap the test command, expected test names, and doc paths per repo):

```yaml
name: CLI Surface Drift
on:
  pull_request:
  push:
    branches: [main]
  workflow_dispatch:
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true
permissions:
  contents: read
jobs:
  cli-surface:
    uses: praetorian-inc/public-workflows/.github/workflows/cli-surface-drift.yml@<SHA>  # v2.x.y
    permissions:
      contents: read
    with:
      gate-test-cmd: "go test ./cmd/brutus -run TestCLISurface -count=1 -v"
      expected-tests: "TestCLISurface,TestCLISurfaceDocLint,TestCLISurfaceGateDetectsRename"
      doc-paths: "docs README.md"
```

Nerva (workspace mode off) also passes `gowork: "off"`.

**Inputs:**

| Input | Default | Purpose |
|---|---|---|
| `gate-test-cmd` | — (required) | The gate test command as IFS-split argv (no quotes, no `KEY=VAL` prefixes); must be verbose (`-v`) so the fail-closed test-name assertions can read the log |
| `expected-tests` | — (required) | Comma-separated test names that must each appear as `--- PASS:`; a missing name is a gate failure |
| `doc-paths` | — (required) | Space-separated `find` arguments for the committed documentation the gate must not rewrite |
| `gowork` | `""` | If non-empty, exported as `GOWORK` for the gate test (e.g. `off` for nerva). Empty leaves `GOWORK` unset |
| `go-version-file` | `go.mod` | Path to `go.mod` (nested module OK). Ignored when `go-version` is set. For a `go.work` repo with no root `go.mod`, point this at a member module |
| `go-version` | `""` | Explicit Go version (e.g. `1.24.0`). When set, takes precedence over `go-version-file` |
| `timeout-minutes` | `15` | Job timeout |

**Notes:** the caller preserves its own `concurrency` group and `permissions` model — this workflow only requires `contents: read`. No `paths:` filter on `on:` (docs-only PRs skip the repo's ci.yml; the drift gate is exactly what docs-only PRs must not skip). No `branches:` filter on `pull_request` — `on.pull_request.branches` matches the BASE, so `branches: [main]` would skip stacked PRs.

### `size-gate.yml` — file and function size gate (callable) (LAB-7587, LAB-7641)

Reports changed Go, TypeScript, JavaScript and Python source over 400 lines as a nonblocking warning, including files over the former 500-line hard limit. Changed functions over 50 lines and JSX components over 150 lines also warn; a previously over-limit function's growth warns even if gaining JSX raises its current threshold. The gate still fails closed on a failed checkout, toolchain setup, `npm ci`, extractor crash, malformed optional legacy baseline, unresolvable in-scope symlink, a spoofed generated header, an added size-lint disabling comment, an unparseable HEAD file or an unmet `min-scanned-files` floor. It does not run or override callers' test jobs.

**Minimal caller:**

```yaml
name: Size Gate
on:
  pull_request:
  push:
    branches: [main]
  workflow_dispatch:
permissions:
  contents: read
jobs:
  size:
    uses: praetorian-inc/public-workflows/.github/workflows/size-gate.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
    with:
      baseline-path: .github/size-baseline.json
```

**Inputs:**

| Input | Default | Purpose |
|---|---|---|
| `baseline-path` | `.github/size-baseline.json` | Optional legacy baseline file in the caller repo. Existing files are validated but entries no longer affect warning severity or check success; a missing file is fine |
| `include-paths` | `""` (whole repo) | Newline-separated git pathspec globs that limit the scope |
| `exclude-paths` | `""` | Newline-separated git pathspec globs removed from the scope |
| `min-scanned-files` | `1` | Fails when fewer in-scope files are measured, so a wrong scope cannot pass vacuously |
| `python-version` | `3.13` | CPython `X.Y` or `X.Y.Z` for the Python extractor, installed with `actions/setup-python`. `ast` differs between versions, so the gate does not use the runner image's `python3`. The default is in the `ubuntu-24.04` toolcache; a version that is not needs the block-mode endpoints below |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Newline-separated allowed endpoints for block mode. Recommended for block mode: `github.com:443`, `api.github.com:443`, `raw.githubusercontent.com:443`, `release-assets.githubusercontent.com:443`, `nodejs.org:443`, `go.dev:443`, `dl.google.com:443`, `registry.npmjs.org:443` |
| `timeout-minutes` | `15` | Job timeout |

**Outputs:** `violations` (integrity error count), `warnings` (source-length and other warning count), `base-sha` (the commit the PR was compared with: the merge ref's first parent on `pull_request`, otherwise a merge-base). On a successful check, file/function warning annotations carry the path, measured length and advisory threshold; function annotations also carry the start line. The check's step summary lists the same paths, and `warnings` remains nonzero even though `violations` is zero. Read the successful Size gate check's annotations/summary on the PR head to assess them; green status alone does not mean there were no warnings.

**Rules:**

- **Scope.** `.go`, `.ts`, `.tsx`, `.js`, `.mjs`, `.cjs`, `.jsx` and `.py` files, narrowed by `include-paths` and `exclude-paths`. JavaScript is measured by the TypeScript rules. Tests are exempt (`_test.go`, `.test.*` and `.spec.*` for every TypeScript and JavaScript extension, `test_*.py`, `*_test.py`, `conftest.py`, Go, TypeScript and JavaScript helpers named `test_util`, `testutils`, `test-helper`, `test_helpers` and the like, and `test/`, `tests/`, `testdata/`, `testutil(s)/`, `testhelper(s)/`, `test-utils/`, `fixtures/`, `__fixtures__/` and `__tests__/` directories). Also exempt: `.d.ts`, `.pb.go`, `_gen.go`, `zz_generated*`, minified `*.min.js`, `.gen.*` TypeScript and JavaScript files, `vendor/`, `node_modules/`, `generated/`, `mock/`, `mocks/`, `__mocks__/`, `e2e/`, and Go files with a `// Code generated … DO NOT EDIT.` header. Adding that header to a file that lacked it at the merge-base fails. Other bundled or generated JavaScript (a `dist/` build, a `.min.mjs`) is in scope; take it out with `exclude-paths`. JavaScript parses under the TypeScript parser, which rejects some syntax that sloppy-mode `.js` and `.cjs` allow, so a file that uses it fails as unparseable: legacy octal literals (`010`; write `0o10`), octal and `\8`/`\9` escapes (`"\01"`, `"\8"`; write `"\x01"`, `"8"`), and HTML-like `<!--` and line-start `-->` comments (write `//`). Flow-annotated JavaScript (`// @flow`) is not JavaScript and fails too. Exclude a file you cannot change.
- **Files.** A newly added or changed in-scope file over 400 lines warns with its length and the former 500-line limit; it never fails merely for length, whether it is new, baselined or unbaselined. Legacy baseline entries may be kept, raised or removed without a size failure; their `files` map must still contain valid non-negative integer lengths, both at HEAD and at the merge-base. Lines break where each language's parser breaks them: `\n` for Go; `\n`, `\r\n` and `\r` for Python; those plus U+2028 and U+2029 for TypeScript and JavaScript.
- **Pull requests and pushes (LAB-7704).** File-size warnings cover added or changed source on the compared head; an untouched long file gets no warning merely for existing. On `pull_request`, symlink and generated-header integrity errors count only for paths the PR touches (including relevant symlink targets). A `push` or `workflow_dispatch` run checks those integrity properties across the repository. An invalid baseline file or extractor failure still fails regardless of length.
- **Functions.** A changed function over 50 lines (a JSX component over 150) warns. Growth of a function already over its merge-base limit also warns, even if a new JSX body puts it below the current component threshold. A previously over-limit function edited without growing still warns if above its current limit; an unchanged function in a changed file does not. JSX inside a `.js` function counts as a component. Matching across files distinguishes unchanged moves from new or copied functions, but no matching outcome makes a length warning fatal.
- **Moves.** A same-language, same-directory move with an unchanged long function does not trigger a function warning by itself. Changed or grown long functions warn wherever they move. Cross-directory or cross-language moves and ambiguous copies are checked as new functions, with the source named when known. JavaScript and TypeScript extensions are treated as one language for matching. A move or copy cannot bypass integrity checks.
- **Symlinks.** A symlink with an in-scope name fails unless it resolves, inside the checkout, to a tracked (or untracked, not ignored) file that is itself in scope: matched by `include-paths`, not matched by `exclude-paths`, and not exempt by the built-in rules (test files, test-only directories such as `testdata/` or `fixtures/`, and `vendor/`, `node_modules/`, mocks and generated directories). That target is then measured on its own path, so a target with a Go generated-code header is exempt like any generated file. Such a link fails if it dangles or leaves the checkout. A symlink to a directory fails, whatever its own name and even when `include-paths` does not match it, unless the directory is inside the checkout, holds no symlinks, and every file under it that is in scope (by the same rules, `include-paths` and `exclude-paths` included) by its own path or by its path through the link is itself such an in-scope path. A directory link that exposes nothing in scope passes. Every file link the gate lists and every directory link in the repo is checked on a push; on a pull request only the links the PR touches count, where a link is touched when the PR changes the link, its target, or anything under a linked directory (see **Pull requests and pushes**).
- **No disable comments.** Added lines may not silence size rules. The gate refuses:
  - Go: bare `//nolint`, `//nolint:funlen|revive|all`, and `revive:disable`.
  - ESLint: a bare `eslint-disable` (any variant), one naming `max-lines` or `max-lines-per-function`, and an `/* eslint … */` config naming either rule. A block comment that spans several lines counts too: it fails at its first added line, or at the edited line when only an inner line changed.
  - ruff and flake8: bare `# noqa`, `# noqa: PLR0915|C0302|R0915`, the file-wide `# ruff: noqa` and `# flake8: noqa`, and an own-line `# ruff: disable[PLR0915]`.
  - pylint: the pragma is read as pylint reads it. The gate refuses `disable`, `disable-next` or `disable-msg` naming `all`, the categories `R` or `C`, `too-many-lines` or `too-many-statements`, or `R0915`, `C0302`, `design` or `format` in any case. It also refuses `skip-file` and `disable-all`.

  A comment the tool would ignore passes: a code prefix such as `PLR09`, an uppercase symbolic name, or `// eslint …` in a line comment. So does a disable for any other rule. The one exception is a lowercase `# noqa: plr0915`, which ruff ignores but the gate still refuses. Only real comments are read, as each language's parser finds them: text inside a string, a regex or JSX text passes, such as `msg := "//nolint"`. A comment is matched to the lines git reports as added, whatever line endings the file uses. A Python file is read in its declared encoding, as UTF-8 the way ruff reads it, and in the encoding pylint and flake8 detect from the raw bytes. A file that does not parse already fails, and so does a Python file whose declared or raw-detected encoding adds or removes line breaks, such as UTF-7, so neither has its comments checked.

**Optional legacy baseline inventory.** Callers can keep their existing `baseline-path` input for compatibility. No baseline is needed to let an oversized file pass. If a caller wants an inventory of files over the former 500-line threshold, the existing writer still produces one without extractors:

```
git clone --depth 1 --branch vX.Y.Z https://github.com/praetorian-inc/public-workflows /tmp/pw
node /tmp/pw/.github/actions/size-gate/cli.mjs baseline --root . --baseline .github/size-baseline.json \
  [--include '<glob>']... [--exclude '<glob>']...
```

It writes every in-scope file over 500 lines. Pass the same globs that the caller passes as `include-paths` and `exclude-paths`. Entries are informational only; changing an entry never silences a source-size warning.

**Upgrading from a 300-line baseline.** Earlier releases wrote entries for files of 301–500 lines. Those entries no longer fail this advisory release; callers may retain or regenerate the inventory during their own pin update.

**Upgrading to a JavaScript-measuring release (v2.22.0 or later).** `.js`, `.mjs`, `.cjs` and `.jsx` source is measured. Exclude genuinely bundled or vendored JavaScript with `exclude-paths` before moving the pin. Existing baselines do not need new JavaScript entries to avoid length failures: the affected source files warn without blocking, and an optional inventory may be updated without a ratchet failure.

**Notes:** no `branches:` filter on `pull_request`, because `on.pull_request.branches` matches the BASE and would skip stacked PRs. No `paths:` filter either. The gate checks out the caller into `repo/` with full history, so the merge-base resolves. It checks out its own sources at `job.workflow_sha` into `_pw/`, and fails if that SHA is empty or the checkout landed on a different commit. Parsing never runs caller code (go/parser, the TypeScript parser for TypeScript and JavaScript, and Python `ast`), so the gate is safe on fork PRs. The parsers run on pinned toolchains: Node 22, the Go version in `extract-go/go.mod`, and the `python-version` input (default 3.13). The job fails if `python3` on PATH is not the interpreter `actions/setup-python` installed. Callers must use `pull_request`, not `pull_request_target`, because the latter checks out the base branch. On `pull_request` the checkout is GitHub's merge ref, a merge of the PR head into the base branch's tip at the time the ref was built. The gate compares with that merge commit's first parent, not `pull_request.base.sha`, which GitHub does not refresh when the base branch moves, so commits that reached the base branch after the PR opened are never attributed to the PR. It reads the event from the runner's `GITHUB_EVENT_NAME` and logs a notice when the first parent differs from `base.sha`. If HEAD is not a merge commit, it falls back to the merge-base with `base.sha`. On `workflow_dispatch` there is no event base, so the gate compares HEAD with its merge-base with the first usable candidate: `origin/HEAD`, then `origin/<SIZE_GATE_DEFAULT_BRANCH>`, which the workflow sets to the caller's default branch (`github.event.repository.default_branch`; a name `git check-ref-format` rejects is ignored with a notice), then `origin/main`, then `HEAD~1`. On a push whose `event.before` is zero or unreachable, it logs a notice and does the same. A candidate whose merge-base with HEAD is HEAD itself is skipped. On a default-branch push with no usable `event.before`, the default-branch candidates are therefore skipped, and the gate falls through to the next one: `HEAD~1` when the default branch is `main`, which checks only the tip commit's changes. A commit with no parent and no other candidate compares with itself, so no diff-scoped source-length warnings apply; whole-tree integrity checks and baseline validation still run.

### `linear-id-required.yml` — Linear issue id required (callable) (LAB-4594)

Fails a pull request that names no Linear issue in a place Linear links from. Linear's GitHub integration links a pull request to an issue, as an attachment with `sourceType` `github`, only from those places, and its merge automation reads only that attachment. A pull request without one leaves its issue open after the merge.

**Minimal caller:**

```yaml
name: Linear issue
on:
  pull_request:
    branches: [main]
    types: [opened, edited, reopened, synchronize]
permissions:
  contents: read
jobs:
  linear-issue:
    uses: praetorian-inc/public-workflows/.github/workflows/linear-id-required.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
```

The check's context is `linear-issue / Linear issue id`. Make it required on the branch in the caller's branch protection or ruleset. Keep `edited` in `types`, so that fixing the title or the body runs the check again.

**Inputs:**

| Input | Default | Purpose |
|---|---|---|
| `team-keys` | every team key in the Praetorian workspace on 2026-12-21 | Space- or newline-separated keys an id may start with. Letters and digits only. A team created later needs a release or the full list here |
| `exempt-authors` | `dependabot[bot]` | Space-separated logins whose pull requests need no issue |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block`. The check runs offline without checking out the caller. Blocked runners need the exact [pinned Go patch](.github/workflows/linear-id-required.yml) in their tool cache. |

Dependabot updates the `actions/setup-go` SHA. Review Go patch updates separately after the seven-day cooldown and bump `go-version` in the workflow and its [self-test](.github/workflows/test-linear-id-required.yml) together.

**Rules:**

- **An id** is a team key, a dash and a number, in any case, with no letter or digit touching it on either side. `eng-1234`, `13T-202` and `yourname/lab-4594-short-name` count. `cve-119618`, `us-east-2` and `loop-18` do not, because `cve`, `east` and `loop` are not team keys.
- **Branch name or title:** the id alone is enough.
- **Body:** the id must follow one of Linear's [magic words](https://linear.app/docs/github) on the same line, such as `Fixes ENG-1234`, `Part of ENG-1234` or `Related to ENG-1234`. A Markdown link or a `linear.app/<workspace>/issue/` URL after the word also counts. A bare id in the body does not count, because Linear does not link from it: on guard, of the pull requests from 2026-10-30 to 2026-11-17 that named an issue only in the body, all 16 with a magic word were linked and 18 of the 22 without one were not.

**Notes:** the check reads only the event payload. It checks out no code and calls no API, so it is safe on fork pull requests. Run from any trigger other than `pull_request` or `pull_request_target`, it fails with an error saying so. A string that happens to match a real key, such as `prod-2` in a branch name, passes. So does one that names the issue in its branch name or title and also says `Skip ENG-1234` or `Ignore ENG-1234` in the body, which tells Linear not to link it: the author chose that.

### `linear-id-org-gate.yml` — org ruleset workflow

Calls `linear-id-required.yml` at `v2.22.10`. A pull request must name an issue, except a pull request into a public repository from a different repository. Private and internal repositories are not exempt.

Do not add admins to `bypass_actors`. Add the `praetorian-ci-version-bumper` app (Integration ID `3393916`) with bypass mode `always`. A required workflow blocks direct pushes, and that app pushes version bumps to the default branch.

A ruleset workflow ignores `types` and does not run on `edited`. After adding the issue id, close and reopen the pull request, or push a commit. Target `~DEFAULT_BRANCH` only, and pin the ruleset to a commit SHA.

### `dependabot-cooldown-org-gate.yml` — org ruleset workflow (ENG-12231)

Fails a pull request in a repository whose Dependabot updates wait fewer than 7 days, or that has workflow files and no Dependabot file. It checks `.github/dependabot.yml` and `.github/dependabot.yaml`, each one that exists.

**Rules:**

- **Every `updates` entry** sets `cooldown.default-days` to a whole number of 7 or more. Any `semver-major-days`, `semver-minor-days` or `semver-patch-days` it sets is also a whole number of 7 or more, because each replaces `default-days` for its update type.
- **A repository with workflow files** has a Dependabot file. A workflow file is a regular file named `*.yml` or `*.yaml` directly in `.github/workflows`. Other files and subdirectories do not count.
- **Neither:** a repository with no workflow files and no Dependabot file passes. The check reports success, not skipped.

**Fixing a failure:** each failing entry gets an error on its own line that names its position in `updates`. Give that entry `cooldown:` with `default-days: 7`, and raise or remove any semver key under 7. With no Dependabot file, add `.github/dependabot.yml` with `version: 2` and an `updates:` list that holds the entry from [Reference `.github/dependabot.yml` block](#reference-githubdependabotyml-block). A file the check cannot read also fails: it needs valid YAML of that shape.

**Ruleset settings:** this workflow creates no ruleset. Target the default branch of every repository (`~DEFAULT_BRANCH`), and pin the ruleset to a commit SHA. Start it in Evaluate mode, and make it Active only after reading the results. Set `bypass_actors` as the `linear-id-org-gate.yml` section says.

### `agents-md-drift.yml` — instruction-file drift detection (AGENTS.md / CLAUDE.md)

Detects when a PR's code changes may have made instruction-file documentation stale. Instruction files are `AGENTS.md` and `CLAUDE.md`: converted repos are AGENTS.md-canonical and leave a one-line `@AGENTS.md` import pointer behind in `CLAUDE.md`, while unconverted repos keep their content in `CLAUDE.md`. A pointer stub with a sibling `AGENTS.md` is resolved to that sibling, so the semantic check reads the file that actually carries the content; a stub with no sibling (a broken conversion) is conservatively kept. **Two-phase design:** a zero-cost shell pre-filter determines which instruction files are relevant to the PR's code changes, then Claude (Haiku) runs a read-only semantic check only when needed. The pre-filter skips the LLM job entirely when no instruction file exists, the PR is docs/config-only, changed files have no instruction-file ancestor in the directory tree, or the author is a bot. When a PR changes code and also edits an applicable instruction file, semantic analysis still runs to evaluate whether that edit adequately reflects the code change. Same-repo-only (fork PRs blocked); draft PRs skipped.

**Minimal caller** (drop this in `.github/workflows/agents-md-drift.yml` of a consumer repo):

```yaml
name: Instruction-File Drift Detection
on:
  pull_request:
    types: [opened, synchronize, ready_for_review]
    # synchronize: intentional — re-check drift on every push since new
    # code changes may introduce new drift against AGENTS.md (and
    # content-carrying CLAUDE.md).
concurrency:
  group: instruction-drift-${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  drift-check:
    uses: praetorian-inc/public-workflows/.github/workflows/agents-md-drift.yml@<SHA>
    permissions:
      contents: read
      pull-requests: write
    secrets:
      ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `skip_extensions` | `.md,.markdown,.rst,.txt,.yml,.yaml,.json,.toml,.png,.jpg,.jpeg,.svg,.gif,.webp,.ico,.lock` | File extensions ignored when deciding whether code (vs docs/config) changed |
| `model` | `claude-haiku-5-5` | Claude model for the semantic drift check |
| `max_turns` | `45` | Max Claude conversation turns for drift analysis |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode |

**Secrets:**

- `ANTHROPIC_API_KEY` — required.

### `agents-md-audit.yml` — instruction-file audit against the authoring standard (ENG-7538)

Grades **content-carrying** instruction files a PR *edited* (`AGENTS.md`, or a `CLAUDE.md` that is not an `@AGENTS.md` pointer stub) against `auditing-agent-instruction-files`. Findings use that skill's classes (`MISLEADS` / `OMITS` / `UNENFORCED` / `COSTS` / `ADVISORY`). Complementary to `agents-md-drift.yml`: drift is PR-diff staleness of cited facts; this job grades the file as it stands at HEAD. It does **not** replace drift.yml. The rubric is the skill files themselves, loaded from `praetorian-inc/palatine` at a pinned SHA — not a second copy inlined into the workflow YAML. Comment-only: findings do not fail the job; merging stays a human decision.

**Minimal caller** (drop this in `.github/workflows/agents-md-audit.yml` of a consumer repo):

```yaml
name: Instruction-File Audit
on:
  pull_request:
    types: [opened, synchronize, ready_for_review]
concurrency:
  group: agents-md-audit-${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  audit:
    uses: praetorian-inc/public-workflows/.github/workflows/agents-md-audit.yml@<SHA>
    permissions:
      contents: read
      pull-requests: write
    secrets:
      ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
      PALATINE_SKILLS_APP_ID: ${{ secrets.PALATINE_SKILLS_APP_ID }}
      PALATINE_SKILLS_PRIVATE_KEY: ${{ secrets.PALATINE_SKILLS_PRIVATE_KEY }}
```

The default rubric is private, so callers forward both App credentials. The action mints an installation-scoped token that expires after one hour and is revoked by the action at job end. The workflow restricts that token to `praetorian-inc/palatine` only with `contents: read`; checkout does not persist it, and it is never passed to the Claude step.

Both App credentials are operationally required to load the default private rubric, but each reusable-workflow secret is schema-optional so missing credentials preserve the green, comment-only skip. Authentication is App-first. `RUBRIC_TOKEN` remains a deprecated compatibility only fallback for callers migrating from the legacy token and for a custom `rubric_repository`; do not add it to new callers. Do not create or distribute a new PAT for this workflow.

When `harden-runner-policy` is `block`, the allowlist must include `api.github.com:443` for token minting in addition to the endpoints required by checkout and audit execution.

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `model` | `claude-haiku-5-5` | Claude model for the audit |
| `max_turns` | `45` | Max Claude conversation turns |
| `rubric_repository` | `praetorian-inc/palatine` | Repo that carries the skill files |
| `rubric_ref` | palatine SHA pin | Commit of `rubric_repository` to load |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode |

**Secrets:**

- `ANTHROPIC_API_KEY` — required.
- `PALATINE_SKILLS_APP_ID` — optional in the reusable schema; required with the private key to load the default private rubric. The App installation must have `contents: read` on `praetorian-inc/palatine`.
- `PALATINE_SKILLS_PRIVATE_KEY` — optional in the reusable schema; matching PEM required operationally with the App ID.
- `RUBRIC_TOKEN` — deprecated compatibility only. The App token takes precedence; this fallback remains temporarily for migrating callers and custom `rubric_repository` overrides. Do not provision a new PAT. Omit all rubric credentials and the workflow skips the LLM step without failing.

### `ts-ci.yml` — TypeScript/Node.js CI (install + typecheck + lint + test)

Reusable workflow for TypeScript/Node.js repositories (Claude plugin repos and other TS projects). Provides consistent `npm ci` + `tsc --noEmit` + `npm run lint` + `npm test` + Harden-Runner. Typecheck and lint auto-skip when `tsconfig.json` or the `lint` script is absent; test fails loudly if `test-script` is missing (set `enable-test: false` to skip tests). Private dependencies (e.g. `@praetorian/claude-tool-sdk`) are **optional** — opt in with `enable-private-deps: true` to mint a short-lived GitHub App token before `npm ci`. A preflight job skips CI on PRs with no TypeScript/JS changes.

**Minimal caller** (drop this in `.github/workflows/ci.yml` of a consumer repo):

```yaml
name: CI
on:
  push: { branches: [main] }
  pull_request: { branches: [main] }
permissions:
  contents: read
jobs:
  ci:
    uses: praetorian-inc/public-workflows/.github/workflows/ts-ci.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
```

**With private dependencies** (repos that consume `@praetorian/claude-tool-sdk`):

```yaml
jobs:
  ci:
    uses: praetorian-inc/public-workflows/.github/workflows/ts-ci.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
    with:
      enable-private-deps: true
      private-deps-repos: claude-tool-sdk
    secrets:
      PLUGIN_CI_APP_ID: ${{ secrets.PLUGIN_CI_APP_ID }}
      PLUGIN_CI_PRIVATE_KEY: ${{ secrets.PLUGIN_CI_PRIVATE_KEY }}
```

**All inputs** (all optional with sensible defaults):

| Input | Default | Purpose |
|---|---|---|
| `working-directory` | `.` | Working dir for the Node.js project |
| `node-version` | `22` | Node.js version |
| `enable-typecheck` | `true` | Run `tsc --noEmit` if `tsconfig.json` exists |
| `enable-lint` | `true` | Run `npm run lint` (skipped if the script is not defined in package.json) |
| `enable-test` | `true` | Run `npm test` |
| `test-script` | `test` | npm script to run for tests (must be a key in package.json scripts) |
| `enable-private-deps` | `false` | Mint a GitHub App token for private-dependency access before `npm ci` |
| `private-deps-owner` | `praetorian-inc` | GitHub org for private dependency access |
| `private-deps-repos` | `""` | Comma-separated repo names the App token is scoped to. **Required** when `enable-private-deps: true` — a blank value would scope the token to every repo the App can access in `private-deps-owner`'s installation |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Newline-separated egress allowlist for block mode |

**Secrets:**

| Secret | Required | Description |
|--------|----------|-------------|
| `PLUGIN_CI_APP_ID` | only when `enable-private-deps: true` | GitHub App ID for private dependency access |
| `PLUGIN_CI_PRIVATE_KEY` | only when `enable-private-deps: true` | GitHub App private key |

**Security posture:** Workflow-level `permissions: contents: read` ceiling. Harden-Runner enabled by default. Preflight job skips CI on non-TypeScript PRs. Runner pinned to `ubuntu-24.04`.

### `ts-release.yml` — npm package publish (GitHub Packages + provenance)

Reusable workflow for publishing a TypeScript/Node.js package to an npm registry — **GitHub Packages (`npm.pkg.github.com`) by default**. The npm sibling of `go-release.yml`. It publishes the version in the package's `package.json` (npm always publishes that version; the triggering tag is only an optional consistency guard). Release gates run explicitly and visibly — `build` → `test` → optional `verify` → `pack` → `publish` — because publishing a pre-packed tarball does **not** re-run `prepublishOnly`/`prepare`, so the published bytes are exactly the ones that were tested and attested.

**Provenance:** npm's built-in `--provenance` only works against `registry.npmjs.org`, **not** GitHub Packages, so build provenance is produced registry-agnostically via `actions/attest-build-provenance` over the packed tarball (`pack` → attest → `publish <tarball>`).

**Packaging constraint:** `pack` runs `npm pack --ignore-scripts`, so the package's `prepack`/`prepare`/`postpack` lifecycle scripts do **not** run — this is what guarantees the attested/published tarball is byte-identical to what the `build`/`test`/`verify` gates produced. Your package must therefore generate all publishable output via `build-script` (default `build`), **not** via a `prepack`/`prepare` hook; a package that relies on those hooks to emit files would otherwise publish a stale or incomplete tarball.

**Minimal caller** — publish an npm-workspace member to GitHub Packages on tag push:

```yaml
name: Publish
on:
  push:
    tags: ['gateway-v*']
permissions:
  contents: read
jobs:
  release:
    uses: praetorian-inc/public-workflows/.github/workflows/ts-release.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
      packages: write       # publish to GitHub Packages via GITHUB_TOKEN
      id-token: write        # provenance attestation
      attestations: write    # provenance attestation
    with:
      install-directory: .          # npm ci at the workspace root
      package-dir: gateway          # build/pack/publish this package
      tag-prefix: gateway-v
      verify-script: check-bundle-drift
```

**Publish to public npmjs.com instead:**

```yaml
jobs:
  release:
    uses: praetorian-inc/public-workflows/.github/workflows/ts-release.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
      packages: write        # required even for npmjs (see note below)
      id-token: write
      attestations: write
    with:
      registry-url: https://registry.npmjs.org
    secrets:
      NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
```

> **Why `packages: write` even when publishing to npmjs:** the reusable `publish` job unconditionally declares `packages`/`id-token`/`attestations: write`. A caller can only *downgrade* a reusable workflow's permissions, never elevate them — granting less than the called job declares makes GitHub reject the call at startup (`startup_failure`, which posts no check run and is easy to miss). Grant the full set; unused scopes are never spent.

**All inputs** (all optional with sensible defaults):

| Input | Default | Purpose |
|---|---|---|
| `install-directory` | `.` | Directory where `npm ci` runs (repo root for workspaces) |
| `package-dir` | `.` | Directory of the package to build, pack and publish |
| `allow-no-lockfile` | `false` | Permit `npm install` when no `package-lock.json`/`npm-shrinkwrap.json` is present. Default false: a lockfile is required so the release is reproducible (`npm ci`). A release via `npm install` is NOT reproducible |
| `node-version` | `22` | Node.js version |
| `registry-url` | `https://npm.pkg.github.com` | npm registry to publish to |
| `scope` | `@praetorian-inc` | npm scope to configure auth for (must equal the org login for GitHub Packages) |
| `enable-install-auth` | `false` | Expose `NODE_AUTH_TOKEN` during `npm ci` so deps on the authenticated registry resolve. Off by default so a publish-capable token never enters the install env (where dependency scripts run); enable only for registry-hosted private deps |
| `tag-prefix` | `v` | Prefix stripped before comparing tag to `package.json` version |
| `verify-version-matches-tag` | `true` | Assert tag (minus prefix) equals `package.json` version; auto-skipped on dry-run or non-tag refs |
| `run-build` | `true` | Run the build script before packing |
| `build-script` | `build` | npm script that produces the publishable output |
| `run-test` | `true` | Run the test script before packing |
| `test-script` | `test` | npm script to run for tests |
| `verify-script` | `""` | Optional extra npm script after build+test (e.g. `check-bundle-drift`) |
| `enable-provenance` | `true` | Attest build provenance over the packed tarball (skipped on dry-run) |
| `dry-run` | `false` | `npm publish --dry-run` (no upload); skips tag check and provenance |
| `enable-private-deps` | `false` | Mint a GitHub App token for private-dependency access before `npm ci` |
| `private-deps-owner` | `praetorian-inc` | GitHub org for private dependency access |
| `private-deps-repos` | `""` | Comma-separated repo names the App token is scoped to. **Required** when `enable-private-deps: true` — a blank value would scope the token to every repo the App can access in `private-deps-owner`'s installation |
| `runner` | `ubuntu-24.04` | Runner label |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Newline-separated egress allowlist for block mode |

**Secrets:**

| Secret | Required | Description |
|--------|----------|-------------|
| `NPM_TOKEN` | any registry except GitHub Packages | Registry auth token, used as `NODE_AUTH_TOKEN` at publish (and at install when `enable-install-auth: true`). Required for `registry.npmjs.org`, JFrog, GitLab, and any other non-GitHub-Packages registry. Unset → falls back to `GITHUB_TOKEN`, which authenticates GitHub Packages only (and needs `packages: write`) |
| `PLUGIN_CI_APP_ID` | only when `enable-private-deps: true` | GitHub App ID for private dependency access |
| `PLUGIN_CI_PRIVATE_KEY` | only when `enable-private-deps: true` | GitHub App private key |

> **Install-time registry auth (`enable-install-auth`, default `false`):** by default `NODE_AUTH_TOKEN` is exported only for the publish step, so `npm ci` runs unauthenticated and the publish-capable token never enters the install environment — where dependency lifecycle scripts run by default and a compromised dependency could otherwise read it. That is the right default when the released package's dependencies all resolve from public registries. If the package *consumes* a dependency from an authenticated registry — e.g. an `@praetorian-inc`-scoped package hosted on GitHub Packages — set `enable-install-auth: true` to expose the token at `npm ci` too. The fallback `GITHUB_TOKEN` stays host-anchored to GitHub Packages; for any other registry without an `NPM_TOKEN` the token is dropped before install so the repo token is never sent to a third party. Git-hosted private deps are covered separately by `enable-private-deps`.
>
> **Remaining limitation:** install and publish share one registry configuration (`registry-url` + `scope`), so "install private GitHub Packages deps while publishing to `registry.npmjs.org`" is not supported in a single run; mirror or pre-install such deps instead.
>
> **Private-dep token vs. install scripts (`enable-private-deps`):** minting the GitHub App token writes `https://x-access-token:<token>@github.com/` URL-rewrite rules into the **global git config before `npm ci`**, so the token is readable from `~/.gitconfig` by any dependency lifecycle script that `npm ci` runs — the same install-script exposure that `enable-install-auth` deliberately avoids for the registry token. The blast radius is bounded (`create-github-app-token` scopes the token to `private-deps-owner` + `private-deps-repos`, and an `always()` step revokes the git config so it can't outlive the job), but a compromised transitive dependency could still read it *during* install. Git-hosted private deps inherently need the credential in git config during resolution, and lifecycle scripts share that environment, so this can't be fully eliminated short of `--ignore-scripts` (which would break deps that need build scripts). Enable `enable-private-deps` only when you actually consume a git-hosted private dependency, and keep `private-deps-repos` as narrow as possible.

**Outputs:** `version` — the `package.json` version that was published.

**Security posture:** Workflow-level `permissions: contents: read` ceiling; the publish job adds `packages`/`id-token`/`attestations: write` (unused grants are never spent). Harden-Runner enabled by default. `persist-credentials: false` on checkout. Runner pinned to `ubuntu-24.04`.

### `markdown-quality.yml` — Markdown lint + format check

Reusable workflow for markdown-heavy repositories (skills, docs, plugin libraries). Runs markdownlint (structural quality) + prettier (table/format alignment) in check mode. Designed for repos with no `package.json` — uses `npx` to download tools on demand.

**Minimal caller** (drop this in `.github/workflows/markdown-quality.yml` of a consumer repo):

```yaml
name: Markdown Quality
on:
  push: { branches: [main] }
  pull_request: { branches: [main] }
permissions:
  contents: read
jobs:
  quality:
    uses: praetorian-inc/public-workflows/.github/workflows/markdown-quality.yml@<SHA>
    permissions:
      contents: read
```

**All inputs** (all optional with sensible defaults):

| Input | Default | Purpose |
|---|---|---|
| `working-directory` | `.` | Working dir for the markdown project |
| `glob` | `**/*.md` | Glob pattern for markdown files |
| `node-version` | `22` | Node.js version for npx |
| `enable-markdownlint` | `true` | Run markdownlint-cli2 |
| `markdownlint-version` | `0.22.1` | Pinned markdownlint-cli2 version |
| `enable-prettier` | `true` | Run prettier table/format check |
| `prettier-version` | `3.8.3` | Pinned prettier version |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | Egress allowlist for block mode |

**Pre-commit hooks (local auto-fix):** See [`templates/markdown/`](templates/markdown/) for canonical `.pre-commit-config.yaml` and `.markdownlint-cli2.jsonc` that run the same checks with `--fix`/`--write` on commit. CI is the enforcement gate; pre-commit hooks are developer convenience.

### `version-bump.yml` — Claude plugin version management

Bumps `.claude-plugin/plugin.json` (and `package.json` if present) after every merge to main. Each merge gets a unique version — no collision between concurrent PRs.

**Caller workflow** (drop this in `.github/workflows/version-bump.yml`):

```yaml
name: Version Bump
on:
  push:
    branches: [main]
jobs:
  version-bump:
    uses: praetorian-inc/public-workflows/.github/workflows/version-bump.yml@SHA  # v3.0.0
    permissions:
      contents: write
    secrets:
      VERSION_BUMPER_APP_ID: ${{ secrets.VERSION_BUMPER_APP_ID }}
      VERSION_BUMPER_PRIVATE_KEY: ${{ secrets.VERSION_BUMPER_PRIVATE_KEY }}
```

**Bump level** is determined from the merged PR's branch name: `release/*` → major, `feat/*` or `feature/*` → minor, everything else → patch. Falls back to patch if the branch can't be resolved.

**Prerequisites for each repo:**

1. The `praetorian-ci-version-bumper` GitHub App must be installed on the repo (Org Settings → Installed GitHub Apps → Configure → add repo)
2. If the repo has old-style branch protection on `main`, add the App to "Allow specified actors to bypass required pull requests"
3. If the repo has repository rulesets with `pull_request` rules, add the App (Integration ID `3393916`) to the bypass actors list
4. Remove `version-check.yml` from the repo — it's obsolete with post-merge bumping

**Migration from PR-based bumping (v2.x):**

The old model bumped versions when PRs opened (`pull_request: [opened, labeled]`). This caused version collision when concurrent PRs got the same version number. The new model bumps after merge, eliminating collisions.

To migrate: change the trigger from `pull_request` to `push`, pin to the v3.0.0 SHA, remove `version-check.yml`, and configure the App bypass (steps above).

**Rollout status** (18 plugin repos):

| Status | Repos |
|--------|-------|
| ✅ Migrated | `praetorian-core` |
| ⬜ Pending | `praetorian-engineering`, `praetorian-capabilities`, `praetorian-sales`, `praetorian-marketing`, `praetorian-finance`, `praetorian-it`, `praetorian-pmo`, `praetorian-pm`, `praetorian-threat-modeling`, `praetorian-redteam`, `praetorian-cloud`, `praetorian-iot`, `praetorian-security`, `praetorian-mobile`, `praetorian-msp`, `praetorian-reporting`, `praetorian-offsec` |

### `version-check.yml` — (deprecated, remove from migrated repos)

Validated PR version bumps in the old PR-based model. Obsolete with post-merge bumping — the bump workflow handles both files atomically. Remove from repos that have migrated to `version-bump.yml` v3.0.0+. As of `v2.21.29`, `pull_request` runs authored by `dependabot[bot]` whose diff modifies only top-level `.github/workflows/*.y(a)ml` files are exempt from the version-bump check (never code, plugin manifests, or mixed diffs).

### `version-set.yml` — Manual version override

Sets the version to an explicit value. Used for major version resets or manual corrections. Not affected by the bump model change.

### `graphify-graph.yml` — Code knowledge graph builder + artifact publisher

Builds a repo's [graphify](https://github.com/safishamsi/graphify) code knowledge graph (`graphify-out/graph.json`) and publishes it as a downloadable artifact, so engineers and agents query the latest graph without each rebuilding the (often 50k+ node) graph locally. graphify has no server — the graph is a file that `graphify query` reads; this workflow is the shared-distribution mechanism (build once in CI, everyone pulls the same artifact). The build is code-only and keyless: `--no-cluster` skips clustering, but graphify still routes any doc/paper/image files to LLM-backed semantic extraction and aborts without an API key — so keyless requires a `.graphifyignore` that excludes those files (which the caller repos ship) and/or a code-only `extract-path`. No LLM key is passed.

```yaml
name: graphify-graph
on:
  push:
    branches: [main]
    paths: ['**/*.go', '.graphifyignore', '.github/workflows/graphify-graph.yml']
  schedule:
    - cron: '0 7 * * 1'
  workflow_dispatch: {}
permissions:
  contents: read
jobs:
  graph:
    uses: praetorian-inc/public-workflows/.github/workflows/graphify-graph.yml@<SHA>  # vX.Y.Z
    permissions:
      contents: read
```

Pull the published graph from a consumer machine: `gh run download -R <owner>/<repo> -n <repo>-graph -D graphify-out`.

**Inputs:** `extract-path` (default `.`; must not begin with `-`), `extract-args` (extra `graphify extract` args, **one token per line** — newline-delimited so a token may contain spaces without quoting; default `--no-cluster`; the workflow always appends `--out .`), `artifact-name` (default `<repo>-graph`; chars `A-Z a-z 0-9 . _ -`), `graphify-version`, `retention-days`, and Harden-Runner controls. (`extract-args` tokens are passed through verbatim; graphify silently ignores unrecognized flags, so a typo is skipped rather than erroring.) **Outputs:** `graph-nodes` — the node count, always a non-negative integer on success (the build fails before it is set if `graph.json` is missing, empty, or unparseable); `artifact-name` — the resolved artifact name (default `<repo>-graph`; chars `A-Z a-z 0-9 . _ -`).

**Supply-chain:** `graphifyy` is PINNED via the `graphify-version` input (default `0.8.35`) — never `latest`/`--upgrade`. Bump deliberately, in lockstep with the `GRAPHIFY_VERSION` pin in the separate `praetorian-claude` monorepo Makefile (this repo has no Makefile). No secrets used (GITHUB_TOKEN only).

### `external-contrib-notify.yml` — External contribution notifier

For praetorian-inc open-source repos. Detects **external contributions** (PRs/issues from non-org-members), creates a Linear issue, posts a Slack notification, and auto-replies on the GitHub thread. Runs on `pull_request_target` + `issues`, so the caller job's `permissions:` block is **required** — the reusable can only restrict, not elevate, the caller's `GITHUB_TOKEN` (org default is read-only), and omitting it causes "Resource not accessible by integration". Prefer the explicit `secrets:` block over `secrets: inherit` to limit forwarding to the declared secrets (it runs on the sensitive `pull_request_target` trigger). Harden-Runner defaults to **`block`** here (not `audit`), allowlisting `api.github.com`, `api.linear.app`, and `slack.com`.

**Minimal caller** (drop this in `.github/workflows/external-contribution.yml`):

```yaml
name: External Contribution Notify
on:
  issues:
    types: [opened, assigned, closed]
  pull_request_target:
    types: [opened, assigned, closed]
jobs:
  notify:
    uses: praetorian-inc/public-workflows/.github/workflows/external-contrib-notify.yml@<SHA>
    permissions:
      contents: read
      issues: write
      pull-requests: write
    secrets:
      EXTERNAL_CONTRIB_APP_ID: ${{ secrets.EXTERNAL_CONTRIB_APP_ID }}
      EXTERNAL_CONTRIB_APP_PRIVATE_KEY: ${{ secrets.EXTERNAL_CONTRIB_APP_PRIVATE_KEY }}
      LINEAR_API_KEY: ${{ secrets.LINEAR_API_KEY }}
      SLACK_BOT_TOKEN: ${{ secrets.SLACK_BOT_TOKEN }}
      LINEAR_TEAM_ID: ${{ secrets.LINEAR_TEAM_ID }}
      SLACK_CHANNEL_ID: ${{ secrets.SLACK_CHANNEL_ID }}
      # optional: LINEAR_ASSIGNEE_ID, LINEAR_PARENT_ISSUE_ID, LINEAR_PROJECT_ID
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `linear-state-name` | `Backlog` | Linear state for created issues |
| `github-org` | `praetorian-inc` | Org to check membership against (members are not "external") |
| `dry-run` | `false` | Log payloads instead of sending (testing) |
| `auto-reply-enabled` | `true` | Post an auto-reply GitHub comment on external contributions |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `block` | `audit` or `block` (this workflow defaults to `block`) |
| `harden-runner-allowed-endpoints` | `api.github.com:443 api.linear.app:443 slack.com:443` | Egress allowlist for block mode |

**Secrets:**

| Secret | Required | Description |
|--------|----------|-------------|
| `EXTERNAL_CONTRIB_APP_ID` | yes | GitHub App ID/Client ID for `praetorian-external-contrib-bot` |
| `EXTERNAL_CONTRIB_APP_PRIVATE_KEY` | yes | App private key (PEM) |
| `LINEAR_API_KEY` | yes | Linear API key for issue creation |
| `SLACK_BOT_TOKEN` | yes | Slack bot token for channel notifications |
| `LINEAR_TEAM_ID` | yes | Linear team ID issues are filed against |
| `SLACK_CHANNEL_ID` | yes | Slack channel ID for the notification |
| `LINEAR_ASSIGNEE_ID` | no | Linear user to assign created issues to |
| `LINEAR_PARENT_ISSUE_ID` | no | Linear parent issue (created issues become sub-issues) |
| `LINEAR_PROJECT_ID` | no | Linear project ID |

### `verify-pins.yml` — Verify public-workflows pins are honest

Verifies that the first-party `praetorian-inc/public-workflows` `uses:` pins in the **caller's** workflows are honest: every pinned 40-char SHA carries a `# vX.Y.Z` version comment, that tag actually exists, and the tag points at exactly that SHA. Prevents the "lying pin comment" failure mode — a hand-edited `@<sha>  # vX.Y.Z` where the tag is missing or resolves to a different commit — which would defeat audits and Dependabot and mask pin divergence across the fleet. Scope is first-party public-workflows pins only; third-party pins (`actions/checkout`, etc.) are out of scope (handled by Dependabot/zizmor).

**Minimal caller** (drop this in `.github/workflows/verify-pins.yml`):

```yaml
name: Verify Pins
on:
  pull_request: { paths: ['.github/workflows/**'] }
  push: { branches: [main], paths: ['.github/workflows/**'] }
permissions:
  contents: read
jobs:
  verify:
    uses: praetorian-inc/public-workflows/.github/workflows/verify-pins.yml@<SHA>  # <tag>
    permissions:
      contents: read
```

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `owner-repo` | `praetorian-inc/public-workflows` | First-party repo whose tags the pins are verified against |
| `enable-harden-runner` | `true` | Install StepSecurity Harden-Runner |
| `harden-runner-policy` | `audit` | `audit` or `block` |
| `harden-runner-allowed-endpoints` | `""` | In block mode, allow `github.com:443`, `api.github.com:443`, `proxy.golang.org:443` and `release-assets.githubusercontent.com:443`, one per line. |

**Before upgrading block-mode callers**, add the last two endpoints to the allowlist. The verifier downloads its pinned YAML library from the Go module proxy. Go setup also needs GitHub release assets when the runner lacks the pinned toolchain.

No secrets required — uses the auto-granted `GITHUB_TOKEN`.

To check a caller locally, run this from its root with Go 1.27 and an authenticated GitHub CLI. The verifier reads the caller's workflows and lists the upstream tags once, following pagination.

```sh
GOWORK=off go run -C /path/to/public-workflows/.github/actions/verify-pins -mod=readonly . -workflows="$PWD/.github/workflows"
```

### `leaderboard-metrics.yml` — Org leaderboard PR metrics (OIDC → SQS)

The caller runs when a PR closes. The reusable workflow processes only merged PRs in `praetorian-inc` repositories. It reads the diff without running PR code and sends metrics for mapped authors to the Guard leaderboard SQS queue using OIDC.

**Public repositories** use `pull_request` because [GitHub blocks `pull_request_target` by default](https://docs.github.com/en/actions/reference/security/securely-using-pull_request_target). Install the caller on every branch that receives merges. Existing private and internal callers can keep `pull_request_target`, which reads the workflow from the default branch.

**Public caller** in `.github/workflows/leaderboard-metrics.yml`

```yaml
name: Leaderboard Metrics
on:
  pull_request:
    types: [closed]
permissions:
  contents: read
  pull-requests: read
  id-token: write
jobs:
  metrics:
    uses: praetorian-inc/public-workflows/.github/workflows/leaderboard-metrics.yml@c351826e6de27cadeb5b32ce81157355b283518b  # v2.16.3
```

**⚠ Pin the FULL 40-char commit SHA** — that is the exact form the OIDC `job_workflow_ref` claim carries, and the AWS IAM trust for the metrics role lists the accepted `job_workflow_ref` value per trusted SHA as a native STS condition key. A caller on any unlisted ref fails the trust match and its metrics stop at AssumeRole. Bumping the pin is a coordinated four-step runbook (add new SHA's `job_workflow_ref` to the guard trust → prod deploy → roll caller pins → remove old value); see the header of `leaderboard-metrics.yml` and [ENG-4164](https://linear.app/praetorianlabs/issue/ENG-4164).

**Caller setup**

- Create a `leaderboard` GitHub environment (no protection rules needed).
- For manual replay, install `.github/workflows/leaderboard-backfill-caller.yml` on the repository's default branch using the [backfill caller template](.github/workflows/leaderboard-backfill.yml). Pin the backfill workflow to its own IAM-approved commit SHA.
- **Do NOT apply the Actions OIDC sub-claim customization** — the IAM trust matches the default `repo:...` sub (native GitHub condition keys, since 2026-07-10), including GitHub's immutable subject-claim format (`repo:praetorian-inc@8173787/...`, automatic for repos created after 2026-07-15), and the customization is repo-wide and breaks Dependabot (GitHub refuses OIDC token issuance for jobs without an environment, which Dependabot's GitHub-managed job can never have — 14T-154). If a repo still carries one from the pre-2026-07-10 onboarding, revert it: `PUT /repos/{owner}/{repo}/actions/oidc/customization/sub` with `{"use_default": true}`.

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `capability_map` | `[]` | JSON array mapping changed paths → capability names for FP-impact attribution. `{"path": "dir/", "name": "cap"}` (fixed name), `{"path": "dir/", "depth": N}` (name from path depth), `{"path": "dir/", "filename": true}` (name from file stem), `{"path": ".", "name": "repo"}` (whole repo). |

No secrets required — OIDC federation (`vars.LEADERBOARD_METRICS_ROLE_ARN`) + org-level vars (`ENGINEER_EMAIL_MAP`, `LEADERBOARD_METRICS_QUEUE_URL`).

**Recovering missing metrics from fork PRs**

GitHub can require approval or withhold `id-token: write` for fork PRs. Confirm which metrics are missing before replay.

1. Check the backfill caller's `jobs.backfill.with.capability_map`. If omitted, backfill reads the current `.github/workflows/leaderboard-metrics.yml` on the default branch. If the live caller has another filename or the map differs, set the merge-time map explicitly. Use `'[]'` only when the live caller used no map.
2. Run **Leaderboard Backfill** from the affected repository's default branch. Enter only the missing PR numbers in `pr_numbers`. Run one batch per map and restore the caller's usual settings afterward.

### `leaderboard-metrics-alarm.yml` — Delivery-failure alarm (scheduled self-check → issue)

Implements [ENG-5689](https://linear.app/praetorianlabs/issue/ENG-5689): a per-repo scheduled self-check that audits the repo's own metrics-caller workflow over a recent window (default 7 days) and flags two anomaly classes — **bad runs** (failed/timed-out/action-required/cancelled/`startup_failure`, the last of which catches workflow-file-level breakage that never executes an in-run step) and **missing runs** (merged PRs with no caller run at all for their head SHA). The alert channel is deliberately **not another red workflow run** — it's an auto-filed/updated GitHub issue (label-driven, one kept open per repo); route to Slack by subscribing the channel to issues carrying the alarm label rather than teaching this workflow to speak Slack. **Evidence ceiling / non-coverage:** a run counts as "delivered" once it reaches ENQUEUE time (the SQS send in `leaderboard-metrics.yml`) — never evidence the metric was scored downstream (that consumer-side failure class, measured instance ENG-5775, needs a separate queue-side alarm); and a repo that never onboarded the metrics caller *or* this alarm stays invisible to both, which is a repo-onboarding control, not this workflow's job. No new secrets — uses the repo's own `GITHUB_TOKEN`, no IAM/OIDC coupling.

**Minimal caller** (drop this in `.github/workflows/leaderboard-metrics-alarm.yml`):

```yaml
name: Leaderboard Metrics Alarm
on:
  schedule:
    - cron: "17 6 * * *"
  workflow_dispatch: {}
permissions:
  contents: read
jobs:
  alarm:
    permissions:
      actions: read
      pull-requests: read
      issues: write
      contents: read
    uses: praetorian-inc/public-workflows/.github/workflows/leaderboard-metrics-alarm.yml@<SHA>  # vX.Y.Z
```

Unlike `leaderboard-metrics.yml`, there is **no IAM/OIDC coupling** here — pin bumps are ordinary edits, no coordinated trust-policy runbook required.

**Inputs** (all optional):

| Input | Default | Purpose |
|---|---|---|
| `metrics-workflow` | `leaderboard-metrics.yml` | File name of the caller workflow to audit. |
| `window-days` | `7` | Lookback window for runs and merged PRs. |
| `grace-hours` | `3` | Skip PRs merged more recently than this (run/index lag). |
| `max-checked-prs` | `300` | Upper bound on merged PRs examined per run; when hit, the window is treated as truncated (evidence incomplete). |
| `alarm-label` | `leaderboard-alarm` | Label identifying the alarm issue this workflow files/updates. |

No secrets required — the caller's own `GITHUB_TOKEN`.

### Internal building blocks (not called directly by consumer repos)

These reusables exist to be composed by the workflows above; consumer repos don't call them directly:

- **`preflight.yml`** — shared preflight for the AI reviewers (`claude-code` / `codex-code` / `gemini-code` / `grok-code`). Determines whether a PR has code changes worth reviewing (skips docs/config-only PRs, saving ~$1–2 of LLM cost per PR at ~30s of runner time), enforces the same-repo-only gate, and honors the `@claude`/`@codex`/`@gemini`/`@grok` mention bypass for commenters with write or admin access, up to the re-review cap (3 per reviewer per PR; the `extra-review-round` label lifts it — see **Re-review cap, queueing and notices**). Takes `mention_keyword` + `reviewer_name` inputs; outputs `has_code`. `synchronize` is intentionally excluded (reviewers run on `opened`/`ready_for_review` only), and `.github/` changes are NOT treated as docs-only — CI config deserves review.

## Available composite actions

### `.github/actions/open-pr` — Idempotent pull request opener (GitHub Octokit Git Data API)

First-party composite action built on GitHub-owned `actions/github-script` (SHA-pinned, pre-bundling `@octokit/rest` and `@actions/core`). Detects working-tree changes against `HEAD` via an isolated temporary index (zero mutation of `HEAD`, local branches, or `.git/index`), then creates a **GitHub-verified signed commit** (`git.createBlob` / `git.createTree` / `git.createCommit` omitting custom author/committer), updates the remote branch (`git.createRef` / `git.updateRef` / `git.deleteRef`), and idempotently creates, updates, or closes the pull request (`pulls.*` / `issues.*`) strictly through Octokit.

**Key properties & constraints:**

- **Zero credentials passed to `git`:** `inputs.token` is passed only to `actions/github-script`'s `github-token` input (never in `env:` and never to any `git` subprocess). `git` runs strictly locally with `protocol.allow=never`, `core.hooksPath=/dev/null`, and `core.fsmonitor=false` — compatible with `actions/checkout` `persist-credentials: false` and shallow `--depth=1` clones.
- **GitHub-verified commits:** Commits created via `git.createCommit` with `GITHUB_TOKEN` or a GitHub App token (omitting `author`/`committer`) are automatically signed and marked **Verified** by GitHub.
- **Action-owned branch:** `branch` is force-updated via `git.updateRef({ force: true })` to a single commit parented on `HEAD` (verified to be an ancestor of remote `base`), including when the branch already exists with no open PR (e.g., after a merged/closed PR or a retry after a failed `pulls.create`). Always pass a dedicated automation branch (never a shared/long-lived branch like `release` or `develop`), serialize concurrent runs with GitHub Actions `concurrency:`, and rely on GitHub branch protection / rulesets for protected branches.
- **Sized for automated sync diffs:** Uploads changed/added files via `git.createBlob` (max 100 MiB per file; submodules/gitlinks are rejected fail-closed). Intended for typical CI sync PRs (1–50 changed files), not multi-thousand-file bulk commits.
- **Trusted checkout boundary & two-job privilege split:** `.git/` (including `.git/config`) and `.gitattributes` must come from a trusted checkout with no untrusted code executed in the same job (e.g. `filter.<driver>.clean`/`.process` runs during local `git add`). When a workflow runs untrusted generators or third-party package installs (`pipx`, `npm`, `go run`), run the generator in a `contents: read` job that uploads only the generated files as an artifact, then check out a fresh trusted copy of the repository, validate the downloaded artifact, and invoke `.github/actions/open-pr` in a separate `contents: write` / `pull-requests: write` job.

**Minimal caller** (pair with `persist-credentials: false` and `concurrency:`):

```yaml
permissions:
  contents: read

concurrency:
  group: sync-pr-${{ github.ref }}
  cancel-in-progress: false

jobs:
  open-pr:
    runs-on: ubuntu-24.04
    permissions:
      contents: write
      pull-requests: write
    steps:
      - uses: actions/checkout@<SHA>
        with:
          persist-credentials: false

      # ... generate changes ...

      - uses: praetorian-inc/public-workflows/.github/actions/open-pr@<SHA>  # vX.Y.Z
        with:
          token: ${{ secrets.GITHUB_TOKEN }}
          branch: automation/update
          add-paths: path/to/generated/file.json
          commit-message: "chore: automated update"
          title: "chore: automated update"
          body: |
            Automated update generated by CI.
          labels: |
            automated
          delete-branch: "true"
```

**Inputs:**

| Input | Required | Default | Purpose |
|---|---|---|---|
| `token` | yes | — | GitHub token with `contents: write` and `pull-requests: write` (passed only to Octokit). Requested labels should already exist (`issues: write` is required only if GitHub must auto-create missing labels). |
| `branch` | yes | — | Dedicated automation PR head branch name (must differ from `base`). Force-updated via `git.updateRef` even when no open PR exists; never pass a shared/long-lived branch. |
| `base` | no | `"main"` | Target PR base branch name. |
| `add-paths` | no | `""` | Newline-separated repo-relative paths to include. Empty includes all working-tree changes. Entries absent from both the working tree and `HEAD` are skipped with a warning; explicitly `.gitignore`d paths fail loudly. |
| `commit-message` | yes | — | Git commit message (may be multiline). |
| `title` | yes | — | Pull request title (single line). |
| `body` | no | `""` | Pull request body text. |
| `labels` | no | `""` | Newline-separated existing label names to apply (missing labels only on existing PRs). |
| `delete-branch` | no | `"false"` | When `"true"` and no changes remain, if `HEAD` matches remote `base`, verifies the remote branch still matches `openPr.head.sha`, deletes the remote branch via `git.deleteRef`, closes the open PR, and posts a comment without touching local branches. When `HEAD` differs from remote `base`, emits a warning and `pull-request-operation=none`. |

**Outputs:**

| Output | Purpose |
|---|---|
| `pull-request-number` | PR number for `created`, `updated`, `closed`, or unchanged open PRs; empty otherwise. |
| `pull-request-url` | PR URL for `created`, `updated`, `closed`, or unchanged open PRs; empty otherwise. |
| `pull-request-operation` | One of `created`, `updated`, `closed`, or `none`. |
| `branch` | Effective head branch name. |

## Pinning requirements

Consumers **must** pin reusable workflow references by SHA (not tag or branch) per the org's supply-chain hardening policy:

```yaml
# ✓ Allowed
uses: praetorian-inc/public-workflows/.github/workflows/go-ci.yml@abc123...def456  # v1.0.0

# ✗ Forbidden (tag and branch refs drift silently)
uses: praetorian-inc/public-workflows/.github/workflows/go-ci.yml@main
uses: praetorian-inc/public-workflows/.github/workflows/go-ci.yml@v1
```

Use [ratchet](https://github.com/sethvargo/ratchet) to auto-pin.

**`leaderboard-metrics.yml` has an extra coupling:** its callers' pinned SHA must also be listed in the AWS IAM trust for the metrics role (the trust matches the OIDC `job_workflow_ref` claim byte-for-byte), so pin bumps follow the coordinated runbook in that workflow's header ([ENG-4164](https://linear.app/praetorianlabs/issue/ENG-4164)) rather than a plain `uses:` edit. The former `@main` exception is closed; during the ENG-4164 migration window the trust temporarily accepts both `@refs/heads/main` and the pinned SHA until the fleet is rolled.

## Keeping pins up to date (Dependabot & release cadence)

Routine `public-workflows` SHA repinning across consumer repositories is owned by **GitHub Dependabot** with a human merge gate — no custom fleet-updater bot and no org-wide `workflows: write` GitHub App token.

### Two-tier operating cadence

| Release tier | Rollout path | Merge gate |
|---|---|---|
| **Routine releases** (default) | Grouped Dependabot opens one `public-workflows` PR per caller repo on its scheduled run (Monday weekly by default; `daily` optional for `<24h` pickup), bypassing the third-party cooldown. | Human review & merge (no auto-merge on workflow updates). |
| **Urgent security releases** | Manually dogfood the newly tagged SHA on primary caller repositories first to verify behavior end-to-end, then let Dependabot sweep the remaining fleet (or trigger a Dependabot check run on high-priority repos). | Human review & merge. |

Dependabot natively writes peeled 40-character commit SHAs, updates clean `# vX.Y.Z` inline comments (passing `verify-pins.yml`), is exempt from `linear-id-required.yml`, and (as of `v2.21.29`) is exempt from `version-check.yml` when a PR modifies only `.github/workflows/*.y(a)ml`.

### Reference `.github/dependabot.yml` block

Add this `github-actions` update entry to each consumer repo's `.github/dependabot.yml` (if the repo also defines local composite actions, replace `directory: "/"` with `directories: ["/", "/.github/actions/*"]`):

```yaml
  - package-ecosystem: "github-actions"
    directory: "/"
    schedule:
      interval: "weekly"
      day: "monday"
    cooldown:
      default-days: 7
      exclude:
        - "praetorian-inc/public-workflows*"
    open-pull-requests-limit: 10
    commit-message:
      prefix: "ci(deps)"
    groups:
      public-workflows:
        patterns:
          - "praetorian-inc/public-workflows*"
      third-party-actions-minor-patch:
        patterns:
          - "*"
        exclude-patterns:
          - "praetorian-inc/public-workflows*"
        update-types:
          - "minor"
          - "patch"
      third-party-actions-major:
        patterns:
          - "*"
        exclude-patterns:
          - "praetorian-inc/public-workflows*"
        update-types:
          - "major"
    ignore:
      # Required on any repo calling leaderboard reusables (OIDC job_workflow_ref IAM SHA lock):
      - dependency-name: "praetorian-inc/public-workflows/.github/workflows/leaderboard-metrics.yml"
      - dependency-name: "praetorian-inc/public-workflows/.github/workflows/leaderboard-backfill.yml"
```

### Caller hygiene rules

- **Keep the trailing `*` on `"praetorian-inc/public-workflows*"`:** Dependabot's `github-actions` ecosystem names reusable workflows by their full workflow path (e.g., `praetorian-inc/public-workflows/.github/workflows/go-ci.yml`). Omitting `*` silently fails to match reusable workflow callers, while exact subpath entries in `ignore:` selectively hold individual workflows such as `leaderboard-metrics.yml`.
- **No trailing prose on `uses:` lines:** Keep the inline comment strictly to `# vX.Y.Z` and move explanatory notes onto a comment line above `uses:`. Dependabot only rewrites `# vX.Y.Z` when the version is the final token on the line; trailing prose causes Dependabot to bump the SHA while leaving the version comment stale (failing `verify-pins.yml`).
- **Hold unmigrated legacy contracts explicitly:** Repos still calling legacy breaking-contract workflows (such as PR-open `v2.x` `version-bump.yml` or pre-migration `ts-ci.yml` without `private-deps-repos`) must list those exact workflow paths under `ignore:` until migrated.
- **Dependabot secrets for private-dependency CI:** Workflows triggered by `dependabot[bot]` pull requests receive **Dependabot secrets**, not Actions secrets. Any `pull_request` CI workflow that requires credentials to fetch private dependencies (e.g., `PLUGIN_CI_APP_ID` / `PLUGIN_CI_PRIVATE_KEY` or a private-repo token) must have those credentials provisioned in Dependabot secrets as well.

## Contributing

1. Workflows in `.github/workflows/*.yml` must SHA-pin all `uses:` references. `ratchet lint` enforces this.
2. Keep the `test-*.yml` workflows passing. Go CI, Graphify and scanner tests use `_test-fixtures/go-minimal/`. TypeScript CI uses `ts-minimal/` and release tests use `go-release/` or `ts-release/`. PRs run read-only workflow validation. The scanner self-tests require `security-events: write` even with uploads disabled, so they run on relevant pushes to `main` or by manual dispatch. The TypeScript dry-run publish also limits write permissions to pushes and manual runs. Use `workflow_dispatch` to test a reviewed branch before merge.
3. Tag new major versions (`vX.Y.Z`) after merge; consumers pin to the SHA of that tagged commit.

## Supply chain context

See https://linear.app/praetorianlabs/issue/ENG-3079 for the CI/CD supply chain hardening initiative that motivates this repo's design.
