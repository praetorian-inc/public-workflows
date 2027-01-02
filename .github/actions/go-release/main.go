package main

import (
	"flag"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strings"

	"github.com/Masterminds/semver/v3"
)

func main() {
	version := flag.String("cleanup", "", "delete a partial GitHub release, retaining its tag")
	flag.Parse()
	var err error
	if *version != "" {
		err = cleanup(*version)
	} else {
		err = resolve()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// Historical releases include short tags and suffixes such as -pre_guard.
// Major-only aliases and build metadata tags must not determine the next release.
var releaseTag = regexp.MustCompile(`^[0-9]+\.[0-9]+(\.[0-9]+(-[a-zA-Z0-9._+-]+)?)?$`)

func latestTag(tags []string, prefix string) string {
	for _, tag := range tags {
		if raw, ok := strings.CutPrefix(tag, prefix); ok && releaseTag.MatchString(raw) {
			return tag
		}
	}
	return ""
}

func resolve() error {
	if os.Getenv("RELEASE_MODE") == "tag-push" {
		tag, ok := strings.CutPrefix(os.Getenv("GITHUB_REF"), "refs/tags/")
		if !ok || tag == "" {
			return fmt.Errorf("tag-push requires a tag ref, got %q", os.Getenv("GITHUB_REF"))
		}
		return output(tag, "", false)
	}

	tags, err := git("tag", "--list", "--sort=-v:refname")
	if err != nil {
		return err
	}
	names := strings.Split(tags, "\n")
	prefix := os.Getenv("TAG_PREFIX")
	previous := latestTag(names, prefix)
	version := prefix + os.Getenv("SEED_VERSION")
	if previous != "" {
		subject, err := git("log", "-1", "--format=%s")
		if err != nil {
			return err
		}
		next, err := increment(strings.TrimPrefix(previous, prefix), bumpLevel(subject, pullRequestBranch()))
		if err != nil {
			return err
		}
		version = prefix + next
	}
	return output(version, previous, !slices.Contains(names, version))
}

func git(args ...string) (string, error) {
	cmd := exec.Command("git", args...)
	cmd.Dir = os.Getenv("GITHUB_WORKSPACE")
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	return strings.TrimSuffix(string(out), "\n"), err
}

func pullRequestBranch() string {
	repo := os.Getenv("GH_REPO")
	if repo == "" {
		return ""
	}
	path := "repos/" + repo + "/commits/" + os.Getenv("GITHUB_SHA") + "/pulls"
	out, err := exec.Command("gh", "api", path, "--jq", ".[0].head.ref // empty").Output()
	if err != nil {
		return "" // PR metadata is optional, including for direct pushes.
	}
	return strings.TrimSpace(string(out))
}

func bumpLevel(subject, branch string) string {
	switch {
	case strings.Contains(subject, os.Getenv("MAJOR_PATTERN")):
		return "major"
	case strings.Contains(subject, os.Getenv("MINOR_PATTERN")):
		return "minor"
	case strings.HasPrefix(branch, "release/"), strings.HasPrefix(branch, "breaking/"):
		return "major"
	case strings.HasPrefix(branch, "feat/"), strings.HasPrefix(branch, "feature/"):
		return "minor"
	default:
		return os.Getenv("DEFAULT_BUMP")
	}
}

func increment(raw, bump string) (string, error) {
	// Increment the numeric version even for a prerelease (1.2.3-rc1 → 1.2.4).
	base, _, _ := strings.Cut(raw, "-")
	v, err := semver.NewVersion(base)
	if err != nil {
		return "", fmt.Errorf("parse version %q: %w", raw, err)
	}
	switch bump {
	case "major":
		return v.IncMajor().String(), nil
	case "minor":
		return v.IncMinor().String(), nil
	case "patch":
		return v.IncPatch().String(), nil
	default:
		return "", fmt.Errorf("invalid bump %q, expected major, minor or patch", bump)
	}
}

func output(version, previous string, create bool) error {
	if version == "" || strings.ContainsAny(version, "\r\n") {
		return fmt.Errorf("invalid version %q", version)
	}
	if !create && os.Getenv("RELEASE_MODE") != "tag-push" {
		fmt.Printf("::warning::Tag %s already exists. Skipping.\n", version)
	}
	fmt.Printf("Resolved version %s (previous %q, create %t)\n", version, previous, create)
	return appendFile("GITHUB_OUTPUT", fmt.Sprintf("version=%s\nprevious_version=%s\ncreate=%t\n", version, previous, create))
}

func appendFile(key, text string) error {
	path := os.Getenv(key)
	if path == "" {
		_, err := fmt.Print(text)
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.WriteString(text)
	return err
}

func cleanup(version string) error {
	fmt.Printf("::warning title=Orphan version tag %s::The tag is immutable. Re-run failed jobs to release it or let the next merge bump past it.\n", version)
	summary := fmt.Sprintf("## Orphan version tag: `%s`\n\nThe release failed or was cancelled. The tag is retained. Use **Re-run failed jobs** to ship the same version, or let the next merge bump past it.\n", version)
	if err := appendFile("GITHUB_STEP_SUMMARY", summary); err != nil {
		return err
	}
	// gh finds both draft and published releases and keeps the tag by default.
	out, err := exec.Command("gh", "release", "delete", "--yes", "--", version).CombinedOutput()
	if err != nil && strings.TrimSpace(string(out)) == "release not found" {
		fmt.Printf("No partial release for %s.\n", version)
		return nil
	}
	if err != nil {
		return fmt.Errorf("delete partial release %s: %w: %s", version, err, out)
	}
	return nil
}
