// ci-plan evaluates repository-owned job filters against a pair of Git trees.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"

	"github.com/bmatcuk/doublestar/v4"
)

type rule struct {
	Include []string `json:"include"`
	Exclude []string `json:"exclude"`
	Always  []string `json:"always"`
}

type decision struct {
	Run    bool   `json:"run"`
	Reason string `json:"reason"`
	Path   string `json:"path,omitempty"`
}

func readRules(path string) (map[string]rule, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var rules map[string]rule
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&rules); err != nil {
		return nil, err
	}
	if dec.Decode(new(any)) != io.EOF || len(rules) == 0 {
		return nil, errors.New("expected one JSON object with at least one job")
	}
	for name, r := range rules {
		if err := r.validate(name); err != nil {
			return nil, err
		}
	}
	return rules, nil
}

func (r rule) validate(name string) error {
	if name == "" || len(r.Include) == 0 {
		return fmt.Errorf("job %q needs a name and an include list", name)
	}
	for _, patterns := range [][]string{r.Include, r.Exclude, r.Always} {
		for _, p := range patterns {
			if p == "" || strings.HasPrefix(p, "/") || strings.HasPrefix(p, "!") || !doublestar.ValidatePattern(p) {
				return fmt.Errorf("job %q has invalid glob %q", name, p)
			}
		}
	}
	return nil
}

func matches(patterns []string, path string) bool {
	for _, pattern := range patterns {
		if doublestar.MatchUnvalidated(pattern, path) {
			return true
		}
	}
	return false
}

func (r rule) decide(paths []string, fallback string) decision {
	if fallback != "" {
		return decision{Run: true, Reason: fallback}
	}
	for _, path := range paths {
		if matches(r.Always, path) || (matches(r.Include, path) && !matches(r.Exclude, path)) {
			return decision{Run: true, Reason: "matched", Path: path}
		}
	}
	return decision{Reason: "no matching change"}
}

func commit(ref string) string {
	if ref == "" {
		return ""
	}
	out, err := exec.Command("git", "rev-parse", "--verify", "--end-of-options", ref+"^{commit}").Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

// Compare the synthetic merge to its first parent for PRs. On pushes, the
// previous tip can be outside a shallow checkout. Never guess a closer base.
func changes(event, base, head string) ([]string, string) {
	to := commit(head)
	switch event {
	case "pull_request":
		if to == "" || commit(to+"^2") == "" {
			return nil, "PR merge parents unavailable"
		}
		base = to + "^1"
	case "local", "push":
	default:
		return nil, "unfiltered event"
	}
	from := commit(base)
	if from == "" || to == "" {
		return nil, "comparison commit unavailable"
	}
	// A move is both a removal and an addition. NUL preserves every filename.
	data, err := exec.Command("git", "diff", "--no-ext-diff", "--no-renames", "--ignore-submodules=none",
		"--no-relative", "--name-only", "-z", from, to, "--").Output()
	if err != nil || len(data) == 0 || data[len(data)-1] != 0 {
		return nil, "empty or unavailable diff"
	}
	return strings.Split(string(data[:len(data)-1]), "\x00"), ""
}

// Ask Git for the same root-relative spelling as diff, even from a subdirectory.
// Only a single tracked regular file (mode 100xxx) identifies the policy safely.
func policyPath(config string) string {
	out, err := exec.Command("git", "--literal-pathspecs", "ls-files", "--full-name", "--stage", "-z", "--", config).Output()
	meta, path, ok := strings.Cut(string(out), "\t")
	if err != nil || !ok || !strings.HasPrefix(meta, "100") || strings.Count(path, "\x00") != 1 {
		return ""
	}
	return strings.TrimSuffix(path, "\x00")
}

func plan(rules map[string]rule, event, base, head, count, policy string) (map[string]decision, error) {
	paths, fallback := changes(event, base, head)
	if event == "pull_request" {
		n, err := strconv.ParseUint(count, 10, 64)
		if err != nil {
			return nil, errors.New("expected a numeric PR changed-file count")
		}
		// Preserve conservative behavior for large PRs and detect short diffs.
		// Splitting a rename can increase the number of paths.
		if fallback == "" && (n == 0 || n > 3000 || n > uint64(len(paths))) {
			fallback = "large or incomplete PR comparison"
		}
		// A PR cannot use its own policy edit to skip required checks.
		if fallback == "" {
			if path := policyPath(policy); path == "" {
				fallback = "policy path unavailable"
			} else if slices.Contains(paths, path) {
				fallback = "policy changed"
			}
		}
	}
	result := make(map[string]decision, len(rules))
	for name, r := range rules {
		result[name] = r.decide(paths, fallback)
	}
	return result, nil
}

// Only fixed labels and planner reasons go to Markdown. Paths, job names and
// existing selector outputs can contain arbitrary text.
func comparison(d decision, expected string) string {
	current := "unavailable"
	switch expected {
	case "run", "true":
		current = "run"
	case "skip", "false":
		current = "skip"
	}
	proposed := "skip"
	if d.Run {
		proposed = "run"
	}
	status := "mismatch"
	if current == "unavailable" {
		status = "unavailable"
	} else if current == proposed {
		status = "match"
	}
	return fmt.Sprintf("CI comparison **%s**. Existing selector **%s**. Planner **%s** (%s).", status, current, proposed, d.Reason)
}

func reportComparison(result map[string]decision, job, expected string) error {
	d, ok := result[job]
	if !ok {
		return fmt.Errorf("missing comparison job %q", job)
	}
	report := comparison(d, expected)
	fmt.Fprintln(os.Stderr, report)

	return appendOutput(os.Getenv("GITHUB_STEP_SUMMARY"), report)
}

func appendOutput(path, text string) error {
	if path == "" {
		return nil
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0600)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(f, text)
	return errors.Join(err, f.Close())
}

func run() error {
	config := flag.String("config", ".github/ci-plan.json", "repository job filters")
	event := flag.String("event", "local", "local, pull_request, push, or another event to run all jobs")
	base := flag.String("base", "", "base revision for a local comparison or previous tip for a push")
	head := flag.String("head", "HEAD", "end revision or PR merge commit")
	count := flag.String("pr-count", "", "reported changed-file count for pull_request")
	job := flag.String("compare-job", "", "job to compare with the existing selector")
	expected := flag.String("expected", "", "existing selector result (run, skip, true or false)")
	selected := flag.String("select-job", "", "job to use for the GitHub Actions skip output")
	output := flag.String("github-output", "", "write action outputs to this file instead of stdout")
	flag.Parse()
	if flag.NArg() != 0 {
		return errors.New("unexpected arguments")
	}
	if *expected != "" && *job == "" {
		return errors.New("--expected requires --compare-job")
	}
	if *selected != "" && *output == "" {
		return errors.New("--select-job requires --github-output")
	}
	rules, err := readRules(*config)
	if err != nil {
		return err
	}
	result, err := plan(rules, *event, *base, *head, *count, *config)
	if err != nil {
		return err
	}
	if *job != "" {
		if err := reportComparison(result, *job, *expected); err != nil {
			return err
		}
	}
	if *output == "" {
		return json.NewEncoder(os.Stdout).Encode(result)
	}
	data, err := json.Marshal(result)
	if err != nil {
		return err
	}
	d, ok := result[*selected]
	return appendOutput(*output, fmt.Sprintf("plan=%s\nskip=%t", data, ok && !d.Run))
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "ci-plan:", err)
		os.Exit(1)
	}
}
