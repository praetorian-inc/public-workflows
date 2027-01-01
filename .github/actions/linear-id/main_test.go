package main

import (
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func testReferences(t *testing.T, keys string) {
	for _, tt := range []struct {
		branch, title, body string
		want                string
	}{
		{"user/lab-4594-fix", "ENG-2", "Refs LAB-3", "branch name: lab-4594"},
		{"AUTO-90", "", "", "branch name: AUTO-90"},
		{"feat_eng-5_x", "", "", "branch name: eng-5"},
		{"feat/13t-202", "", "", "branch name: 13t-202"},
		{"", "ACCRC-12: rerun", "Fixes ENG-6", "title: ACCRC-12"},
		{"", "fix(ui): row height (eng-77)", "", "title: eng-77"},
		{"", "👋 ENG-8ſ", "", "title: ENG-8"},
		{"", "", "Summary\r\nRefs LAB-7\r\nFixes ENG-2", "body: LAB-7"},
		{"", "", "Resolves: ENG-4.", "body: ENG-4"},
		{"", "", "- Related  to ENG-8", "body: ENG-8"},
		{"", "", "Closes [ENG-11](https://linear.app/p/issue/ENG-11)", "body: ENG-11"},
		{"", "", "Fixes https://linear.app/p/issue/ENG-1/title", "body: ENG-1"},
		{"fix/cve-119618", "us-east-2", "Fixes CVE-2024-1234", ""},
		{"feat/xeng-12", "ENG-12a", "Fixes ENG-12a", ""},
		{"feat/eng-thing", "ENG-", "Fixes\nENG-1", ""},
		{"", "", "Part\nof ENG-2", ""},
		{"", "", "Related: [ENG-4049](https://linear.app/p/issue/ENG-4049)", ""},
		{"", "", "Follow-up (ENG-11215 and ENG-11213).", ""},
		{"", "", "prefixes ENG-1", ""},
		{"9ENG-1", "", "FixesENG-1", ""},
		{"", "", "Fixes https://linear.app/p/issues/ENG-1", ""},
		{"", "", "1Fixes ENG-1", "body: ENG-1"},
		{"ſAL-1", "", "Fixeſ ENG-1", ""},
		{"", "", "Fixes https://linearXapp/p/issue/ENG-1", ""},
		{"", "", "Refs http://linear.app/p/issue/ENG-1", "body: ENG-1"},
		{"ENG-1, ENG-2", "", "", "branch name: ENG-1"},
		{"İOT-1", "", "", ""},
	} {
		pr := pullRequest{branch: tt.branch, title: tt.title, body: tt.body}
		got, ok := pr.check("pull_request", keys, "")
		if tt.want == "" {
			if ok || !strings.HasPrefix(got, "::error title=No Linear issue named::") {
				t.Errorf("%+v: expected failure, got %q", tt, got)
			}
		} else if !ok || got != "Linear issue named in the "+tt.want {
			t.Errorf("%+v: got %q", tt, got)
		}
	}
}

func TestLinkingKeywords(t *testing.T) {
	for _, word := range []string{
		"close", "closes", "closed", "closing", "fix", "fixes", "fixed", "fixing",
		"resolve", "resolves", "resolved", "resolving", "complete", "completes",
		"completed", "completing", "implement", "implements", "implemented",
		"implementing", "linear issue", "ref", "refs", "references", "part of",
		"contributes to", "toward", "towards", "relates to", "related to",
	} {
		pr := pullRequest{body: word + " eng-1"}
		if where, got := pr.findIssue([]string{"ENG"}); where != "body" || got != "eng-1" {
			t.Errorf("body %q matched %q in %s", pr.body, got, where)
		}
	}
}

func TestPolicy(t *testing.T) {
	exe := filepath.Join(t.TempDir(), "linear-id")
	if out, err := exec.Command("go", "build", "-o", exe, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v: %s", err, out)
	}

	for _, tt := range []struct {
		env     []string
		pass    bool
		message string
	}{
		{[]string{"TITLE=ENG-3"}, true, "title: ENG-3"},
		{[]string{"BODY=Fixes ENG-4"}, true, "body: ENG-4"},
		{[]string{"GITHUB_EVENT_NAME=pull_request_target", "TEAM_KEYS=LAB\tabc", "BRANCH=abc-1"}, true, "branch name: abc-1"},
		{[]string{"TEAM_KEYS=ABC", "BRANCH=ENG-1"}, false, "No Linear issue named"},
		{[]string{"TEAM_KEYS=KEY", "TITLE=KEY-2"}, false, "No Linear issue named"},
		{[]string{"EXEMPT_AUTHORS=dependabot[bot]", "AUTHOR=dependabot[bot]"}, true, "needs no Linear issue"},
		{[]string{"EXEMPT_AUTHORS=dependabot[bot] renovate[bot]", "AUTHOR=renovate[bot]"}, true, "needs no Linear issue"},
		{[]string{"EXEMPT_AUTHORS=dependabot[bot]", "AUTHOR=dependabot"}, false, "No Linear issue named"},
		{[]string{"AUTHOR=dependabot[bot]"}, false, "No Linear issue named"},
		{[]string{"GITHUB_EVENT_NAME=workflow_dispatch", "BRANCH=ENG-1"}, false, "Call linear-id-required.yml from a pull_request trigger"},
		{[]string{"GITHUB_EVENT_NAME=push", "EXEMPT_AUTHORS=bot", "AUTHOR=bot", "BRANCH=ENG-1"}, false, "Call linear-id-required.yml from a pull_request trigger"},
		{[]string{"TEAM_KEYS=ENG EN.G", "EXEMPT_AUTHORS=bot", "AUTHOR=bot"}, false, "team-keys holds 'EN.G'"},
		{[]string{"TEAM_KEYS=ENG\r\nLAB", "BRANCH=ENG-1"}, false, "team-keys holds"},
		{[]string{"TEAM_KEYS=", "BRANCH=ENG-1"}, false, "team-keys is empty"},
	} {
		cmd := exec.Command(exe)
		cmd.Env = append([]string{"GITHUB_EVENT_NAME=pull_request", "TEAM_KEYS=ENG"}, tt.env...)
		got, err := cmd.CombinedOutput()
		if (err == nil) != tt.pass || !strings.Contains(string(got), tt.message) {
			t.Errorf("%q: %v, got %q", tt.env, err, got)
		}
	}
}

func TestFailureAdvice(t *testing.T) {
	message, ok := (pullRequest{}).check("pull_request", "ENG\n13T", "")
	if ok {
		t.Fatal("accepted a PR without an issue")
	}
	for _, want := range []string{
		"Branch name", "yourname/eng-1234-short-description", "Copy git branch name",
		"Title", "ENG-1234: Fix the export button", "Body", "Fixes ENG-1234",
		"A bare id in the body is not enough", "Close and reopen the pull request, or push a commit.",
		"only when the workflow lists edited.", "Team keys: ENG 13T",
	} {
		if !strings.Contains(message, want) {
			t.Errorf("missing guidance %q", want)
		}
	}
}
