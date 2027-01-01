package main

import (
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"
	"unicode"
)

var teamKey = regexp.MustCompile(`^[A-Za-z0-9]+$`)
var edges = regexp.MustCompile(`^[^[:alnum:]]|[^[:alnum:]]$`)

// Linear's closing, non-closing and relation keywords must share a line with the ID.
const keyword = `close|closes|closed|closing|fix|fixes|fixed|fixing|resolve|resolves|resolved|resolving|` +
	`complete|completes|completed|completing|implement|implements|implemented|implementing|` +
	`linear[[:space:]]+issue|ref|refs|references|part[[:space:]]+of|contributes[[:space:]]+to|` +
	`toward|towards|relates[[:space:]]+to|related[[:space:]]+to`

type pullRequest struct {
	author, branch, title, body string
}

func main() {
	pr := pullRequest{
		author: os.Getenv("AUTHOR"),
		branch: os.Getenv("BRANCH"),
		title:  os.Getenv("TITLE"),
		body:   os.Getenv("BODY"),
	}
	message, ok := pr.check(os.Getenv("GITHUB_EVENT_NAME"), os.Getenv("TEAM_KEYS"), os.Getenv("EXEMPT_AUTHORS"))
	fmt.Println(message)
	if !ok {
		os.Exit(1)
	}
}

func splitList(value string) []string {
	return strings.FieldsFunc(value, func(r rune) bool {
		return r == ' ' || r == '\t' || r == '\n'
	})
}

func (pr pullRequest) check(event, teamKeys, exemptAuthors string) (string, bool) {
	if event != "pull_request" && event != "pull_request_target" {
		return fmt.Sprintf("::error::Call linear-id-required.yml from a pull_request trigger. This run is a %s event, which has no pull request to read.", event), false
	}

	keys := splitList(teamKeys)
	if len(keys) == 0 {
		return "::error::team-keys is empty.", false
	}
	for _, key := range keys {
		if !teamKey.MatchString(key) {
			return fmt.Sprintf("::error::team-keys holds '%s'. A Linear team key is letters and digits only.", key), false
		}
	}
	if slices.Contains(splitList(exemptAuthors), pr.author) {
		return fmt.Sprintf("Opened by %s, which needs no Linear issue.", pr.author), true
	}

	if where, match := pr.findIssue(keys); match != "" {
		return fmt.Sprintf("Linear issue named in the %s: %s", where, match), true
	}
	return missingIssue + strings.Join(keys, " "), false
}

func (pr pullRequest) findIssue(keys []string) (string, string) {
	id := `(?:` + strings.ToLower(strings.Join(keys, "|")) + `)-[0-9]+(?:$|[^[:alnum:]])`
	bare := regexp.MustCompile(`(?:^|[^[:alnum:]])` + id)
	if match := firstMatch(bare, pr.branch); match != "" {
		return "branch name", match
	}
	if match := firstMatch(bare, pr.title); match != "" {
		return "title", match
	}
	linked := regexp.MustCompile(`(?:^|[^[:alpha:]])(?:` + keyword +
		`)[[:space:]:]+\[?(?:https?://linear\.app/[^/[:space:]]+/issue/)?` + id)
	for line := range strings.SplitSeq(pr.body, "\n") {
		if match := firstMatch(linked, line); match != "" {
			return "body", match
		}
	}
	return "", ""
}

// Fold ASCII only. Unicode case folding would accept ſ as S and K as K.
func firstMatch(pattern *regexp.Regexp, text string) string {
	lower := []byte(text)
	for i, b := range lower {
		if b <= unicode.MaxASCII {
			lower[i] = byte(unicode.ToLower(rune(b)))
		}
	}
	match := pattern.FindIndex(lower)
	if match == nil {
		return ""
	}
	return edges.ReplaceAllString(text[match[0]:match[1]], "")
}

const missingIssue = `::error title=No Linear issue named::This pull request names no Linear issue where Linear links from, so the issue will not move to Done when it merges.

Name the issue in one of these places:
  Branch name  the id anywhere in it, e.g. yourname/eng-1234-short-description
               (Linear's 'Copy git branch name', Cmd/Ctrl+Shift+., makes one)
  Title        the id anywhere in it, e.g. ENG-1234: Fix the export button
  Body         a magic word and then the id, on one line, e.g. Fixes ENG-1234
               (also Closes, Resolves, Part of, Related to, Refs)

A bare id in the body is not enough: Linear links from the body only after a magic word.
Close and reopen the pull request, or push a commit. Editing the title or body re-runs this check only when the workflow lists edited.

Team keys: `
