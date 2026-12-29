package main

import (
	"context"
	"encoding/json"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

type workflowRun struct {
	Number     int    `json:"run_number"`
	Event      string `json:"event"`
	Branch     string `json:"head_branch"`
	Status     string `json:"status"`
	Conclusion string `json:"conclusion"`
	SHA        string `json:"head_sha"`
	Commit     struct {
		Tree string `json:"tree_id"`
	} `json:"head_commit"`
}

func gh(args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "gh", args...).Output()
}

// Scope the query to this workflow. Manual runs can pass with different jobs.
func pushChanges(head string, query func(...string) ([]byte, error)) ([]string, string) {
	repo, ref := os.Getenv("GITHUB_REPOSITORY"), os.Getenv("GITHUB_REF")
	branch, isBranch := strings.CutPrefix(ref, "refs/heads/")
	file, ok := strings.CutPrefix(os.Getenv("GITHUB_WORKFLOW_REF"), repo+"/.github/workflows/")
	file, sameRef := strings.CutSuffix(file, "@"+ref)
	number, err := strconv.Atoi(os.Getenv("GITHUB_RUN_NUMBER"))
	if head == "" || repo == "" || !isBranch || branch == "" || !ok || !sameRef ||
		file == "" || strings.Contains(file, "/") || err != nil || number < 1 {
		return nil, "push context unavailable"
	}

	endpoint := "repos/" + repo + "/actions/workflows/" + url.PathEscape(file) + "/runs"
	data, err := query("api", "--method", "GET", endpoint,
		"-f", "branch="+branch, "-f", "event=push", "-f", "status=success",
		"-F", "per_page=100", "-F", "exclude_pull_requests=true")
	if err != nil {
		return nil, "workflow history unavailable"
	}
	return sinceSuccess(head, branch, number, data)
}

func sinceSuccess(head, branch string, number int, data []byte) ([]string, string) {
	var page struct {
		Runs []workflowRun `json:"workflow_runs"`
	}
	if json.Unmarshal(data, &page) != nil {
		return nil, "workflow history unavailable"
	}

	// Prefer the nearest first-parent success over API order or completion time.
	log, err := exec.Command("git", "log", "--first-parent", "--no-show-signature", "-n", "51", "--format=%H %T", head).Output()
	if err != nil || len(log) == 0 {
		return nil, "commit history unavailable"
	}
	commits := strings.Split(strings.TrimSpace(string(log)), "\n")
	_, tree, _ := strings.Cut(commits[0], " ")
	passed := make(map[string]bool)
	for _, run := range page.Runs {
		if run.Event != "push" || run.Branch != branch || run.Status != "completed" ||
			run.Conclusion != "success" || run.Number < 1 || run.Number >= number ||
			run.SHA == "" || run.Commit.Tree == "" {
			continue
		}
		if run.Commit.Tree == tree {
			return nil, ""
		}
		passed[run.SHA+" "+run.Commit.Tree] = true
	}
	for _, entry := range commits[1:] {
		if passed[entry] {
			sha, _, _ := strings.Cut(entry, " ")
			return changes("push", sha, head)
		}
	}
	return nil, "no verified push in history"
}
