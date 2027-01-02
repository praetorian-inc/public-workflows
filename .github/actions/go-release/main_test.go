package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestBumps(t *testing.T) {
	t.Setenv("MAJOR_PATTERN", "[major-release]")
	t.Setenv("MINOR_PATTERN", "[minor-release]")
	t.Setenv("DEFAULT_BUMP", "patch")

	for _, tc := range []struct{ tag, subject, branch, want string }{
		{"1.2.3", "fix", "main", "1.2.4"},
		{"0.0.0", "init", "", "0.0.1"},
		{"10.20.30", "fix", "", "10.20.31"},
		{"1.2", "fix", "", "1.2.1"},
		{"1.0.1-pre-guard-0", "fix", "", "1.0.2"},
		{"2.0.0-rc1", "feat", "feat/new", "2.1.0"},
		{"1.2.3", "", "feature/new", "1.3.0"},
		{"1.2.3", "", "release/v2", "2.0.0"},
		{"0.0.0", "", "breaking/api", "1.0.0"},
		{"1.2.3", "fix [minor-release]", "breaking/api", "1.3.0"},
		{"1.2.3", "[minor-release] [major-release]", "feat/new", "2.0.0"},
	} {
		got, err := increment(tc.tag, bumpLevel(tc.subject, tc.branch))
		if err != nil || got != tc.want {
			t.Errorf("%+v: got %q, %v", tc, got, err)
		}
	}
	if _, err := increment("1.2.3", "patchh"); err == nil {
		t.Error("accepted invalid bump")
	}
}

func TestResolve(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("GITHUB_WORKSPACE", dir)
	t.Setenv("GIT_DIR", filepath.Join(dir, ".git"))
	t.Setenv("GIT_CONFIG_GLOBAL", os.DevNull)
	t.Setenv("GH_REPO", "")
	t.Setenv("RELEASE_MODE", "auto-tag-from-main")
	t.Setenv("TAG_PREFIX", "release-")
	t.Setenv("SEED_VERSION", "1.0.0")
	t.Setenv("MAJOR_PATTERN", "[major-release]")
	t.Setenv("MINOR_PATTERN", "[minor-release]")
	t.Setenv("DEFAULT_BUMP", "minor")
	path := filepath.Join(dir, "out")
	t.Setenv("GITHUB_OUTPUT", path)

	check := func(want string) {
		t.Helper()
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := resolve(); err != nil {
			t.Fatal(err)
		}
		if got, err := os.ReadFile(path); err != nil || string(got) != want {
			t.Fatalf("got %q, %v, want %q", got, err, want)
		}
	}

	if _, err := git("init", "-q"); err != nil {
		t.Fatal(err)
	}
	check("version=release-1.0.0\nprevious_version=\ncreate=true\n")
	if _, err := git("-c", "user.name=test", "-c", "user.email=test@example.org", "commit", "--allow-empty", "-m", "fix", "-m", "[major-release]"); err != nil {
		t.Fatal(err)
	}
	for _, tag := range []string{"seed-legacy", "v99.0.0", "release-99", "release-91.2.bad", "release-90.0.0+build", "release-2.9.1", "release-2.10.0-rc1"} {
		if _, err := git("tag", tag); err != nil {
			t.Fatal(err)
		}
	}
	check("version=release-2.11.0\nprevious_version=release-2.10.0-rc1\ncreate=true\n")

	t.Setenv("TAG_PREFIX", "seed-")
	t.Setenv("SEED_VERSION", "legacy")
	check("version=seed-legacy\nprevious_version=\ncreate=false\n")

	t.Setenv("RELEASE_MODE", "tag-push")
	t.Setenv("GITHUB_REF", "refs/heads/main")
	if err := resolve(); err == nil || !strings.Contains(err.Error(), "tag ref") {
		t.Fatalf("expected rejection of a branch ref, got %v", err)
	}
	t.Setenv("GITHUB_REF", "refs/tags/v1.0.0-rc1")
	check("version=v1.0.0-rc1\nprevious_version=\ncreate=false\n")
}

func TestCleanupReportsRetainedTagEvenWhenGitHubCLIIsUnavailable(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	path := filepath.Join(dir, "summary")
	t.Setenv("GITHUB_STEP_SUMMARY", path)
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := cleanup("v1.2.3"); !errors.Is(err, exec.ErrNotFound) {
		t.Fatalf("expected cleanup failure, got %v", err)
	}
	if summary, err := os.ReadFile(path); err != nil || !strings.Contains(string(summary), "v1.2.3") {
		t.Fatalf("missing tag in recovery instructions %q: %v", summary, err)
	}
}
