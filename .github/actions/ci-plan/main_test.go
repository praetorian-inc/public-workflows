package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestRules(t *testing.T) {
	config := `{"web":{"include":["web/**"],"exclude":["web/**/*.md","web/**/*.{spec,test}.{ts,tsx}"],
		"always":["web/{assets,browser}/**/*.spec.ts","ci.yml"]}}`
	rules, err := parseRules([]byte(config))
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		path string
		want bool
	}{
		{"web/docs/a.md", false}, {"web/a.test.ts", false}, {"web/lib/a.spec.tsx", false},
		{"web/assets/a.spec.ts", true}, {"web/browser/sub/a.spec.ts", true},
		{"web/unknown", true}, {"ci.yml", true}, {"other.go", false},
	} {
		d := rules["web"].decide([]string{"web/docs/readme.md", tc.path}, "")
		if d.Run != tc.want || tc.want && d.Path != tc.path {
			t.Errorf("%q: got %+v, want run=%t", tc.path, d, tc.want)
		}
	}
}

func TestInvalidRules(t *testing.T) {
	for _, bad := range []string{
		"{}", "null", `{"a":{}}`, `{"a":{"include":["["]}}`, `{"a":{"include":[""]}}`,
		`{"a":{"include":["/src/**"]}}`, `{"a":{"include":["!docs/**"]}}`,
		`{"a":{"include":["*"],"excude":["src"]}}`, `{"a":{"include":["*"]}} {}`,
		`{"a":{"include":["*"]},"a":{"include":["docs/**"]}}`,
		`{"a":{"include":["*"],"include":["docs/**"]}}`, `{"a":{"Include":["*"]}}`,
	} {
		if _, err := parseRules([]byte(bad)); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
}

func TestCLI(t *testing.T) {
	summary := filepath.Join(t.TempDir(), "summary")
	t.Setenv("GITHUB_STEP_SUMMARY", summary)
	cmd := exec.Command("go", "run", "-mod=readonly", ".", "--working-directory=testdata",
		"--config=jobs.json", "--event=workflow_dispatch", "--compare-job=all", "--expected=run")
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil || !json.Valid(out) || strings.Count(string(out), "\n") != 1 {
		t.Fatalf("expected one line of JSON, got %q (%v)", out, err)
	}
	args := []string{"--config=testdata/jobs.json", "--event=workflow_dispatch"}
	var stdout strings.Builder
	if err := run(append(args, "--compare-job=docs", "--expected=skip"), &stdout); err != nil {
		t.Fatal(err)
	}
	if stdout.String() != string(out) {
		t.Fatalf("comparison changed the plan: %s vs %s", out, stdout.String())
	}
	data, err := os.ReadFile(summary)
	if err != nil || strings.Count(string(data), "\n") != 2 ||
		!strings.Contains(string(data), "**match**") || !strings.Contains(string(data), "**mismatch**") {
		t.Fatalf("unexpected summary: %q (%v)", data, err)
	}
	for arg, want := range map[string]string{
		"--compare-job=missing": `missing comparison job "missing"`,
		"--expected=run":        "--expected requires --compare-job",
		"--select-job=docs":     "--select-job requires --github-output",
	} {
		if err := run(append(args, arg), io.Discard); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: got %v, want %s", arg, err, want)
		}
	}
}

func TestComparison(t *testing.T) {
	for expected, status := range map[string]string{
		"true": "match", "run": "match", "skip": "mismatch", "false": "mismatch",
		"": "unavailable", "unknown": "unavailable",
	} {
		got := comparison(decision{Run: true, Reason: "matched", Path: "private.txt"}, expected)
		if !strings.Contains(got, "**"+status+"**") || strings.Contains(got, "private.txt") {
			t.Errorf("unexpected report for %q: %s", expected, got)
		}
	}
}

func fixtureRepo(t *testing.T, policy string) func(...string) string {
	t.Helper()
	dir := t.TempDir()
	t.Chdir(dir)
	t.Setenv("GIT_CONFIG_GLOBAL", os.DevNull)
	t.Setenv("GIT_DIR", filepath.Join(dir, ".git"))
	t.Setenv("GIT_WORK_TREE", dir)
	t.Setenv("GIT_INDEX_FILE", filepath.Join(dir, ".git", "index"))
	git := func(args ...string) string {
		t.Helper()
		out, err := exec.Command("git", args...).CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	git("init", "-b", "fixture")
	git("config", "user.name", "Test")
	git("config", "user.email", "test@example.org")
	if err := os.WriteFile("policy.json", []byte(policy), 0600); err != nil {
		t.Fatal(err)
	}
	git("add", "policy.json")
	git("commit", "-m", "base")
	return git
}

func TestReliableCount(t *testing.T) {
	for _, tc := range []struct {
		reported uint64
		paths    int
		want     bool
	}{
		{0, 1, false}, {1, 1, true}, {1, 2, true}, {2, 1, false},
		{3000, 3000, true}, {3001, 3001, false},
	} {
		if reliableCount(tc.reported, tc.paths) != tc.want {
			t.Errorf("reported %d, found %d paths: want reliable=%t", tc.reported, tc.paths, tc.want)
		}
	}
}

func TestActionSelection(t *testing.T) {
	git := fixtureRepo(t, `{"go":{"include":["**/*.go"]}}`)
	if err := os.Symlink("policy.json", "link.json"); err != nil {
		t.Fatal(err)
	}
	git("add", "link.json")
	git("commit", "-m", "link")
	commit := func(path, text string) string {
		t.Helper()
		if err := os.WriteFile(path, []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
		git("add", path)
		git("commit", "-m", path)
		return git("commit-tree", "HEAD^{tree}", "-p", "HEAD^", "-p", "HEAD", "-m", "merge")
	}
	policy := commit("policy.json", `{"go":{"include":["**/*.go","lifecycle.json"]}}`)
	embedded := commit("lifecycle.json", "{}")
	docs := commit("README.md", "Documentation")
	if err := os.Mkdir("sub", 0700); err != nil {
		t.Fatal(err)
	}
	// Every PR replay must ignore both newer commits and unstaged edits.
	invalid := commit("policy.json", `{"go":{"include":["**"],"include":["docs/**"]}}`)
	if err := os.WriteFile("policy.json", []byte("invalid working copy"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile("local.json", []byte(`{"go":{"include":["**/*.go"]}}`), 0600); err != nil {
		t.Fatal(err)
	}
	t.Run("ambiguous policy", func(t *testing.T) {
		output := filepath.Join(t.TempDir(), "output")
		summary := filepath.Join(t.TempDir(), "summary")
		t.Setenv("GITHUB_STEP_SUMMARY", summary)
		err := run([]string{"--event=pull_request", "--config=policy.json", "--head", invalid,
			"--pr-count=1", "--select-job=go", "--github-output", output}, io.Discard)
		if err == nil || !strings.Contains(err.Error(), "duplicate") {
			t.Fatalf("expected duplicate key error, got %v", err)
		}
		if _, err := os.Stat(output); !os.IsNotExist(err) {
			t.Errorf("expected no outputs on failure, got %v", err)
		}
		if data, err := os.ReadFile(summary); err != nil || !strings.Contains(string(data), "Run all enabled checks") {
			t.Errorf("missing fallback guidance in %q (%v)", data, err)
		}
	})
	absolute := filepath.Join(git("rev-parse", "--show-toplevel"), "policy.json")
	for _, tc := range []struct {
		name, head, config, key, reason string
		skip                            bool
	}{
		{"docs", docs, "policy.json", "go", "no matching change", true},
		{"docs from subdirectory", docs, "../policy.json", "go", "no matching change", true},
		{"embedded data", embedded, "policy.json", "go", "matched", false},
		{"policy", policy, "policy.json", "go", "policy changed", false},
		{"dot prefix", policy, "./policy.json", "go", "policy changed", false},
		{"absolute", policy, absolute, "go", "policy changed", false},
		{"parent", policy, "../policy.json", "go", "policy changed", false},
		{"symlink", docs, "link.json", "go", "policy unavailable", false},
		{"untracked policy", docs, "local.json", "go", "policy unavailable", false},
		{"unknown job", docs, "policy.json", "missing", "job not configured", false},
		{"no selection", docs, "policy.json", "", "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if strings.HasPrefix(tc.config, "../") {
				t.Chdir("sub")
			}
			output := filepath.Join(t.TempDir(), "output")
			summary := filepath.Join(t.TempDir(), "summary")
			t.Setenv("GITHUB_STEP_SUMMARY", summary)
			args := []string{"--event=pull_request", "--config", tc.config, "--head", tc.head,
				"--pr-count=1", "--select-job", tc.key, "--github-output", output}
			if err := run(args, io.Discard); err != nil {
				t.Fatal(err)
			}
			out, err := os.ReadFile(output)
			plan, selection, _ := strings.Cut(string(out), "\n")
			payload, ok := strings.CutPrefix(plan, "plan=")
			var decisions map[string]decision
			want := fmt.Sprintf("skip=%t\nreason=%s\n", tc.skip, tc.reason)
			if err != nil || !ok || json.Unmarshal([]byte(payload), &decisions) != nil || selection != want {
				t.Fatalf("unexpected outputs %q (%v)", out, err)
			}
			if d := decisions["go"]; tc.key == "go" && (d.Run == tc.skip || d.Reason != tc.reason) {
				t.Errorf("unexpected decision %+v", d)
			}
			if tc.key != "" {
				report, err := os.ReadFile(summary)
				if err != nil || !strings.Contains(string(report), tc.reason) || strings.Contains(string(report), "lifecycle.json") {
					t.Errorf("unexpected selection summary %q (%v)", report, err)
				}
			}
		})
	}
}

func TestCommittedChanges(t *testing.T) {
	git := fixtureRepo(t, `{"compile":{"include":["**/*.go"]},"docs":{"include":["*.txt"]}}`)
	if err := os.WriteFile("a\nb.go", []byte("package x"), 0600); err != nil {
		t.Fatal(err)
	}
	git("add", ".")
	git("commit", "-m", "add")
	git("mv", "a\nb.go", "unit.txt")
	git("commit", "-m", "rename")
	git("rm", "unit.txt")
	git("commit", "-m", "remove")
	merge := git("commit-tree", "HEAD^1^{tree}", "-p", "HEAD~3", "-p", "HEAD~1", "-m", "merge")
	for _, tc := range []struct {
		event, base, head, count string
		compile, docs            bool
	}{
		{"local", "HEAD~3", "HEAD~2", "", true, false},
		{"push", "HEAD~2", "HEAD~1", "", true, true},
		{"local", "HEAD~1", "HEAD~2", "", true, true},
		{"push", "HEAD~1", "HEAD", "", false, true},
		{"local", "HEAD~2", "HEAD~3", "", true, false},
		{"push", "missing", "HEAD", "", true, true},
		{"push", "HEAD", "HEAD", "", true, true},
		{"workflow_dispatch", "HEAD~1", "HEAD", "", true, true},
		{"pull_request", "", "HEAD", "1", true, true},
		{"pull_request", "", merge, "1", false, true},
		{"pull_request", "", merge, "2", true, true},
		{"pull_request", "", merge, "0", true, true},
	} {
		got, err := (request{event: tc.event, base: tc.base, head: tc.head, count: tc.count, config: "policy.json"}).plan()
		if err != nil || got["compile"].Run != tc.compile || got["docs"].Run != tc.docs {
			t.Errorf("%+v: got %+v, %v", tc, got, err)
		}
	}
	if _, err := (request{event: "pull_request", head: merge, count: "unknown", config: "policy.json"}).plan(); err == nil {
		t.Error("accepted malformed change count")
	}

	// A subdirectory invocation must still see changes outside that directory.
	git("config", "diff.relative", "true")
	if err := os.Mkdir("sub", 0700); err != nil {
		t.Fatal(err)
	}
	t.Chdir("sub")
	paths, fallback := changes("local", "HEAD~3", commit("HEAD~2"))
	if len(paths) != 1 || paths[0] != "a\nb.go" {
		t.Errorf("expected repository-relative paths, got %q (%s)", paths, fallback)
	}
}
