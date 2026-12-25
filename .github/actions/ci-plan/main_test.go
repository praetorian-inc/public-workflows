package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestRules(t *testing.T) {
	path := filepath.Join(t.TempDir(), "rules.json")
	config := `{"web":{"include":["web/**"],"exclude":["web/**/*.md","web/**/*.{spec,test}.{ts,tsx}"],
		"always":["web/{assets,browser}/**/*.spec.ts","ci.yml"]}}`
	if err := os.WriteFile(path, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	rules, err := readRules(path)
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
	path := filepath.Join(t.TempDir(), "rules.json")
	for _, bad := range []string{
		"{}", "null", `{"a":{}}`, `{"a":{"include":["["]}}`, `{"a":{"include":[""]}}`,
		`{"a":{"include":["*"],"excude":["src"]}}`, `{"a":{"include":["*"]}} {}`,
	} {
		if err := os.WriteFile(path, []byte(bad), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := readRules(path); err == nil {
			t.Errorf("accepted %s", bad)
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

func TestCommittedChanges(t *testing.T) {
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
	git("commit", "--allow-empty", "-m", "base")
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
	rules := map[string]rule{"compile": {Include: []string{"**/*.go"}}, "docs": {Include: []string{"*.txt"}}}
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
		{"pull_request", "", merge, "3001", true, true},
	} {
		got, err := plan(rules, tc.event, tc.base, tc.head, tc.count)
		if err != nil || got["compile"].Run != tc.compile || got["docs"].Run != tc.docs {
			t.Errorf("%+v: got %+v, %v", tc, got, err)
		}
	}
	if _, err := plan(rules, "pull_request", "", merge, "unknown"); err == nil {
		t.Error("accepted malformed change count")
	}
}
