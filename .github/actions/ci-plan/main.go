// ci-plan evaluates repository-owned job filters against a pair of Git trees.
package main

import (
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
	strictjson "sigs.k8s.io/json"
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

func parseRules(data []byte) (map[string]rule, error) {
	var rules map[string]rule
	violations, err := strictjson.UnmarshalStrict(data, &rules)
	if err != nil {
		return nil, err
	}
	if len(violations) != 0 {
		return nil, errors.Join(violations...)
	}
	if len(rules) == 0 {
		return nil, errors.New("expected at least one job")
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
	if len(paths) == 0 {
		return decision{Reason: "tree already passed"}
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
func changes(event, base, to string) ([]string, string) {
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

// Read the same tree we diff. Never follow a PR's symlink or read an
// unrelated working copy when replaying a merge from another checkout.
func committedPolicy(head, config string) (string, []byte, error) {
	if head == "" {
		return "", nil, errors.New("PR commit unavailable")
	}
	out, err := exec.Command("git", "--literal-pathspecs", "ls-tree", "--full-name", "-z", head, "--", config).Output()
	if err != nil {
		return "", nil, err
	}
	// ls-tree -z emits "mode type object-id\tpath\x00" for each entry.
	meta, path, ok := strings.Cut(string(out), "\t")
	fields := strings.Fields(meta)
	if !ok || len(fields) != 3 || fields[1] != "blob" ||
		!strings.HasPrefix(fields[0], "100") || strings.Count(path, "\x00") != 1 {
		return "", nil, errors.New("expected a single regular policy file in the PR commit")
	}
	data, err := exec.Command("git", "cat-file", "blob", fields[2]).Output()
	return strings.TrimSuffix(path, "\x00"), data, err
}

// A rename can produce two paths, so only a short diff indicates missing files.
func reliableCount(reported uint64, paths int) bool {
	return reported > 0 && reported <= 3000 && reported <= uint64(paths)
}

type request struct {
	event, base, head, count, config, selected string
	sinceSuccess                               bool
}

func (q request) plan() (map[string]decision, error) {
	head := commit(q.head)
	policy := q.config
	var data []byte
	var err error
	var count uint64
	if q.event == "pull_request" {
		count, err = strconv.ParseUint(q.count, 10, 64)
		if err != nil {
			return nil, errors.New("expected a numeric PR changed-file count")
		}
		policy, data, err = committedPolicy(head, q.config)
		if err != nil && q.selected != "" {
			// Without a policy we can only report the caller's requested job.
			return map[string]decision{q.selected: {Run: true, Reason: "policy unavailable"}}, nil
		}
	} else {
		data, err = os.ReadFile(q.config)
	}
	if err != nil {
		return nil, err
	}
	rules, err := parseRules(data)
	if err != nil {
		return nil, err
	}
	var paths []string
	var fallback string
	if q.event == "push" && q.sinceSuccess {
		paths, fallback = pushChanges(head, gh)
	} else {
		paths, fallback = changes(q.event, q.base, head)
	}
	if q.event == "pull_request" && fallback == "" {
		switch {
		case !reliableCount(count, len(paths)):
			fallback = "large or incomplete PR comparison"
		case slices.Contains(paths, policy):
			fallback = "policy changed"
		}
	}
	result := make(map[string]decision, len(rules))
	for name, r := range rules {
		result[name] = r.decide(paths, fallback)
	}
	return result, nil
}

func (d decision) action() string {
	if d.Run {
		return "run"
	}
	return "skip"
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
	proposed := d.action()
	status := "mismatch"
	if current == "unavailable" {
		status = "unavailable"
	} else if current == proposed {
		status = "match"
	}
	return fmt.Sprintf("CI comparison **%s**. Existing selector **%s**. Planner **%s** (%s).", status, current, proposed, d.Reason)
}

func report(text string) error {
	fmt.Fprintln(os.Stderr, text)
	return appendOutput(os.Getenv("GITHUB_STEP_SUMMARY"), text)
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

func run(args []string, stdout io.Writer) error {
	var q request
	flags := flag.NewFlagSet("ci-plan", flag.ContinueOnError)
	flags.Func("working-directory", "change to the caller's checkout before planning", os.Chdir)
	flags.StringVar(&q.config, "config", ".github/ci-plan.json", "repository job filters")
	flags.StringVar(&q.event, "event", "local", "local, pull_request, push, or another event to run all jobs")
	flags.StringVar(&q.base, "base", "", "base revision for a local comparison or previous tip for a push")
	flags.BoolVar(&q.sinceSuccess, "since-last-success", false, "compare branch pushes against successful runs of the current workflow")
	flags.StringVar(&q.head, "head", "HEAD", "end revision or PR merge commit")
	flags.StringVar(&q.count, "pr-count", "", "reported changed-file count for pull_request")
	flags.StringVar(&q.selected, "select-job", "", "job to use for the GitHub Actions skip output")
	job := flags.String("compare-job", "", "job to compare with the existing selector")
	expected := flags.String("expected", "", "existing selector result (run, skip, true or false)")
	output := flags.String("github-output", "", "write action outputs to this file instead of stdout")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("unexpected arguments")
	}
	if *expected != "" && *job == "" {
		return errors.New("--expected requires --compare-job")
	}
	if q.selected != "" && *output == "" {
		return errors.New("--select-job requires --github-output")
	}
	result, err := q.plan()
	if err != nil {
		if q.selected != "" {
			return errors.Join(err, report("CI selection failed. Run all enabled checks."))
		}
		return err
	}
	if *job != "" {
		d, ok := result[*job]
		if !ok {
			return fmt.Errorf("missing comparison job %q", *job)
		}
		if err := report(comparison(d, *expected)); err != nil {
			return err
		}
	}
	if *output == "" {
		return json.NewEncoder(stdout).Encode(result)
	}
	return writeOutputs(*output, q.selected, result)
}

func writeOutputs(path, selected string, result map[string]decision) error {
	data, err := json.Marshal(result)
	if err != nil {
		return err
	}
	d, ok := result[selected]
	if !ok && selected != "" {
		d = decision{Run: true, Reason: "job not configured"}
	}
	if selected != "" {
		summary := fmt.Sprintf("CI selection **%s** (%s).", d.action(), d.Reason)
		if err := report(summary); err != nil {
			return err
		}
	}
	return appendOutput(path, fmt.Sprintf("plan=%s\nskip=%t\nreason=%s", data, ok && !d.Run, d.Reason))
}

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil && !errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(os.Stderr, "ci-plan:", err)
		os.Exit(1)
	}
}
