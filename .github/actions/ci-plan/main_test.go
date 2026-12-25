package main

import (
	"encoding/json"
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
		`{"a":{"include":["/src/**"]}}`, `{"a":{"include":["!docs/**"]}}`,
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

func TestCLI(t *testing.T) {
	dir := t.TempDir()
	bin, summary := filepath.Join(dir, "ci-plan"), filepath.Join(dir, "summary")
	if out, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	t.Setenv("GITHUB_STEP_SUMMARY", summary)
	if err := os.WriteFile(summary, []byte("Earlier result\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cli := func(job, expected string) *exec.Cmd {
		return exec.Command(bin, "--config=testdata/jobs.json", "--event=workflow_dispatch",
			"--compare-job", job, "--expected", expected)
	}
	for _, cmd := range []*exec.Cmd{cli("all", "run"), cli("docs", "skip")} {
		out, err := cmd.Output()
		if err != nil || !json.Valid(out) || strings.Count(string(out), "\n") != 1 {
			t.Fatalf("expected one line of JSON, got %q (%v)", out, err)
		}
	}
	data, err := os.ReadFile(summary)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(string(data), "\n"), "\n")
	if len(lines) != 3 || lines[0] != "Earlier result" ||
		!strings.Contains(lines[1], "**match**") || !strings.Contains(lines[2], "**mismatch**") {
		t.Fatalf("unexpected summary: %q", data)
	}
	out, err := cli("missing", "run").CombinedOutput()
	if err == nil || !strings.Contains(string(out), `missing comparison job "missing"`) {
		t.Fatalf("expected missing job error, got %q (%v)", out, err)
	}
	out, err = cli("", "run").CombinedOutput()
	if err == nil || !strings.Contains(string(out), "--expected requires --compare-job") {
		t.Fatalf("expected unpaired flag error, got %q (%v)", out, err)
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

	// A subdirectory invocation must still see changes outside that directory.
	git("config", "diff.relative", "true")
	if err := os.Mkdir("sub", 0700); err != nil {
		t.Fatal(err)
	}
	t.Chdir("sub")
	paths, fallback := changes("local", "HEAD~3", "HEAD~2")
	if len(paths) != 1 || paths[0] != "a\nb.go" {
		t.Errorf("expected repository-relative paths, got %q (%s)", paths, fallback)
	}
}
