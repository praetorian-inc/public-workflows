package main

import (
	"strings"
	"testing"
)

func TestReference(t *testing.T) {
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
		{"", "", "Summary\r\nRefs LAB-7\r\nFixes ENG-2", "body: Refs LAB-7"},
		{"", "", "Resolves: ENG-4.", "body: Resolves: ENG-4"},
		{"", "", "- Related  to ENG-8", "body: Related  to ENG-8"},
		{"", "", "Closes [ENG-11](https://linear.app/p/issue/ENG-11)", "body: Closes [ENG-11"},
		{"", "", "Fixes https://linear.app/p/issue/ENG-1/title", "body: Fixes https://linear.app/p/issue/ENG-1"},
		{"fix/cve-119618", "us-east-2", "Fixes CVE-2024-1234", ""},
		{"feat/xeng-12", "ENG-12a", "Fixes ENG-12a", ""},
		{"feat/eng-thing", "ENG-", "Fixes\nENG-1", ""},
		{"", "", "Part\nof ENG-2", ""},
		{"", "", "Related: [ENG-4049](https://linear.app/p/issue/ENG-4049)", ""},
		{"", "", "Follow-up (ENG-11215 and ENG-11213).", ""},
		{"", "", "prefixes ENG-1", ""},
		{"ſAL-1", "", "Fixeſ ENG-1", ""},
	} {
		pr := pullRequest{branch: tt.branch, title: tt.title, body: tt.body}
		got, ok := pr.check("pull_request", "ENG LAB 13T\nAUTO ACCRC SAL", "")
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
		if where, got := pr.findIssue([]string{"ENG"}); where != "body" || got != pr.body {
			t.Errorf("body %q matched %q in %s", pr.body, got, where)
		}
	}
}

func TestPolicy(t *testing.T) {
	for _, tt := range []struct {
		event, keys, exemptions, author, branch string
		pass                                    bool
		message                                 string
	}{
		{"pull_request_target", "ABC", "", "human", "abc-1", true, "branch name: abc-1"},
		{"pull_request", "ABC", "", "human", "ENG-1", false, "No Linear issue named"},
		{"pull_request", "ENG", "dependabot[bot]", "dependabot[bot]", "", true, "needs no Linear issue"},
		{"pull_request", "ENG", "dependabot[bot] renovate[bot]", "renovate[bot]", "", true, "needs no Linear issue"},
		{"pull_request", "ENG", "dependabot[bot]", "dependabot", "", false, "No Linear issue named"},
		{"pull_request", "ENG", "", "dependabot[bot]", "", false, "No Linear issue named"},
		{"push", "ENG", "bot", "bot", "ENG-1", false, "Call linear-id-required.yml from a pull_request trigger"},
		{"pull_request", "EN.G", "bot", "bot", "", false, "team-keys holds 'EN.G'"},
		{"pull_request", "ENG\r\nLAB", "", "human", "ENG-1", false, "team-keys holds"},
		{"pull_request", "", "", "human", "ENG-1", false, "team-keys is empty"},
	} {
		pr := pullRequest{author: tt.author, branch: tt.branch}
		if got, ok := pr.check(tt.event, tt.keys, tt.exemptions); ok != tt.pass || !strings.Contains(got, tt.message) {
			t.Errorf("%+v: got %q", tt, got)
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
