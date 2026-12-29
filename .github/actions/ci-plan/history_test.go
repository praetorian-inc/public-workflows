package main

import (
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
)

func TestPushHistory(t *testing.T) {
	git := fixtureRepo(t, `{}`)
	t.Setenv("GITHUB_REPOSITORY", "org/example")
	t.Setenv("GITHUB_REF", "refs/heads/team/main")
	t.Setenv("GITHUB_WORKFLOW_REF", "org/example/.github/workflows/check.yml@refs/heads/team/main")
	t.Setenv("GITHUB_RUN_NUMBER", "4")
	if err := os.Mkdir("src", 0700); err != nil {
		t.Fatal(err)
	}
	write := func(path string) {
		t.Helper()
		if err := os.WriteFile(path, []byte("data"), 0600); err != nil {
			t.Fatal(err)
		}
		git("add", path)
		git("commit", "-m", path)
	}
	record := func(ref string, number int) string {
		return fmt.Sprintf(`{"event":"push","head_branch":"team/main","status":"completed","conclusion":"success",
			"run_number":%d,"head_sha":%q,"head_commit":{"tree_id":%q}}`,
			number, git("rev-parse", ref), git("rev-parse", ref+"^{tree}"))
	}
	write("src/app")
	first := record("HEAD", 1)
	unrelated := record(git("commit-tree", "HEAD^{tree}", "-m", "other history"), 1)
	git("mv", "src/app", "src/test_app")
	git("commit", "-m", "move into excluded path")
	second := record("HEAD", 2)
	write("README")
	write("src/test_only")
	head := git("rev-parse", "HEAD")
	current := record(head, 4)
	duplicate := record(git("commit-tree", "HEAD^{tree}", "-m", "same contents"), 3)
	r := rule{Include: []string{"src/**"}, Exclude: []string{"src/test_*"}}
	removed := decision{Run: true, Reason: "matched", Path: "src/app"}
	unverified := decision{Run: true, Reason: "no verified push in history"}
	t.Run("API error", func(t *testing.T) {
		denied := func(...string) ([]byte, error) { return nil, os.ErrPermission }
		if got := r.decide(pushChanges(head, denied)); !got.Run || got.Reason != "workflow history unavailable" {
			t.Fatalf("failed query: %+v", got)
		}
	})
	for _, tc := range []struct {
		name string
		runs []string
		want decision
	}{
		{"unverified rename", []string{first}, removed},
		{"failed push", []string{first, strings.Replace(second, "success", "failure", 1)}, removed},
		{"manual success", []string{first, strings.Replace(second, "push", "workflow_dispatch", 1)}, removed},
		{"nearest success", []string{first, second}, decision{Reason: "no matching change"}},
		{"identical tree", []string{first, duplicate}, decision{Reason: "tree already passed"}},
		{"different branch", []string{strings.Replace(duplicate, "main", "other", 1)}, unverified},
		{"rerun", []string{current, first}, removed},
		{"no success", nil, unverified},
		{"success outside first-parent history", []string{unrelated}, unverified},
		{"invalid response", []string{"!"}, decision{Run: true, Reason: "workflow history unavailable"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			query := func(args ...string) ([]byte, error) {
				want := []string{"api", "--method", "GET", "repos/org/example/actions/workflows/check.yml/runs",
					"-f", "branch=team/main", "-f", "event=push", "-f", "status=success",
					"-F", "per_page=100", "-F", "exclude_pull_requests=true"}
				if !slices.Equal(args, want) {
					t.Fatalf("unexpected gh arguments: %q", args)
				}
				return []byte(`{"workflow_runs":[` + strings.Join(tc.runs, ",") + `]}`), nil
			}
			if got := r.decide(pushChanges(head, query)); got != tc.want {
				t.Errorf("got %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestMissingPushContextRuns(t *testing.T) {
	git := fixtureRepo(t, `{"build":{"include":["src/**"]}}`)
	t.Setenv("GITHUB_WORKFLOW_REF", "")
	git("commit", "--allow-empty", "-m", "no change")
	q := request{event: "push", head: "HEAD", base: "HEAD^", config: "policy.json", sinceSuccess: true}
	got, err := q.plan()
	if err != nil || !got["build"].Run || got["build"].Reason != "push context unavailable" {
		t.Fatalf("missing context: %+v, %v", got, err)
	}
}
