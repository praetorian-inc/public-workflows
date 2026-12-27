# ci-plan

Use the same Go command to explain a local diff and to preview job selection
in a read-only GitHub Actions job. The caller owns its paths, event policy,
permissions, and required checks. Keep private rules and fixtures in that repo.

## Try locally

Build with Go 1.25 or newer from this directory, then run the binary at
the root of the repository you want to check.

```sh
go build -o /tmp/ci-plan .
```

Example caller file at `.github/ci-plan.json`:

```json
{
  "browser": {
    "include": ["web/**"],
    "exclude": ["web/**/*.md", "web/**/*.{test,spec}.{ts,tsx}"],
    "always": [".github/ci-plan.json", ".github/workflows/browser.yml", "web/e2e/**"]
  },
  "api": {
    "include": ["service/**", ".github/ci-plan.json", ".github/workflows/api.yml"]
  }
}
```

```sh
/tmp/ci-plan --base "$(git merge-base origin/main HEAD)" --head HEAD
```

Paths are relative to the repository root, even when Git's `diff.relative`
setting is enabled. A changed path triggers a job if it matches `always`, or if it
matches `include` and misses `exclude`. Patterns use slash-separated
[doublestar](https://github.com/bmatcuk/doublestar) globs. Each job needs
at least one include. The command rejects duplicate JSON keys and unknown
fields. Use the exact lowercase field names shown above. Cover the policy
file and the relevant workflow in each job. The JSON result gives a boolean
`run`, a reason and, on a match, the first triggering path.

## Preview in CI

Check out the caller with at least two commits of history. The action sets up
Go from its own `go.mod` with caching disabled. Use a separate job when the
application requires a different toolchain.
Pin the action to a full commit SHA and include its matching release tag
for callers that run `verify-pins.yml`.

```yaml
- uses: praetorian-inc/public-workflows/.github/actions/ci-plan@<commit-sha>  # vX.Y.Z
```

The optional `working-directory` input selects the caller checkout. The
`config` input overrides the policy filename relative to that directory.
On PRs the planner reads a regular file from the merge commit being evaluated.
Local and push comparisons use the working copy, so you can try rules
before committing.

Pass `select-job` to receive `skip` and `reason` outputs for one exact job key.
The step summary also reports the reason. Only a known job with a negative decision
returns `true`. A PR editing the policy selects every job. If the committed
policy is unavailable, selection reports a run for the requested job only.
Without a selection, an unavailable policy is an error. Check the action's
outcome before using `skip`, as [go-ci.yml](../../workflows/go-ci.yml) does.

For a comparison, pass `compare-job` and the existing selector's output in
`expected` (`run`, `skip`, `true` or `false`). A nonempty `expected` requires
`compare-job`. The CLI accepts the same flags.
Each comparison appends both decisions and the planner reason to the step
summary. Disagreements and unavailable selector outputs are informational.
A missing job key is an error. Run previews in an independent job with
`continue-on-error: true`.

Treat paths in the `plan` output as untrusted data. Keep required checks independent
of a PR's proposed policy until the caller validates the expected job list
and protects policy changes.

The action compares both sides of a rename and includes deletions. It compares a
PR's merge commit to its first parent and a push to its previous tip. A
multi-commit push may require more history. Missing history, a failed or empty
diff, a PR reporting zero or over 3,000 files, fewer paths than reported,
or other events select all configured jobs. Malformed configuration or PR
counts fail the command.
To reproduce a pull request, use `--event pull_request --head <merge-sha> --pr-count <count>`.
For a push, use `--event push --base <before-sha> --head <after-sha>`.
