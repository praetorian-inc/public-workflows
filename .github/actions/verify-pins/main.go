package main

import (
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"regexp"
	"strings"
)

func main() {
	repo := flag.String("repo", "praetorian-inc/public-workflows", "owner/repository whose pins to verify")
	dir := flag.String("workflows", ".github/workflows", "caller workflow directory")
	flag.Parse()
	if err := verify(os.DirFS(*dir), *repo, listTags); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// GitHub lists the commit for both lightweight and annotated tags.
func listTags(repo string) (map[string]string, error) {
	cmd := exec.Command("gh", "api", "--paginate", "repos/"+repo+"/tags?per_page=100",
		"--jq", ".[] | [.name, .commit.sha] | @tsv")
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("list tags for %s: %w", repo, err)
	}
	tags := make(map[string]string)
	for line := range strings.Lines(string(out)) {
		tag, sha, _ := strings.Cut(strings.TrimSpace(line), "\t")
		tags[tag] = sha
	}
	return tags, nil
}

type pin struct {
	location, sha, tag string
}

func findPins(workflows fs.FS, repo string) ([]pin, error) {
	if !regexp.MustCompile(`^[\w.-]+/[\w.-]+$`).MatchString(repo) {
		return nil, fmt.Errorf("expected owner/repository, got %q", repo)
	}
	// Only check full SHA pins. The first token after the first # names the tag.
	uses := regexp.MustCompile(`^\s*(?:-\s*)?uses:\s*['"]?` + regexp.QuoteMeta(repo) +
		`/[^@]+@([[:xdigit:]]{40})[^#]*(?:#\s*([\w./+-]+))?`)
	var pins []pin
	err := fs.WalkDir(workflows, ".", func(path string, entry fs.DirEntry, err error) error {
		if err != nil || !entry.Type().IsRegular() {
			return err
		}
		data, err := fs.ReadFile(workflows, path)
		if err != nil {
			return err
		}
		for i, line := range strings.Split(string(data), "\n") {
			if match := uses.FindStringSubmatch(line); match != nil {
				pins = append(pins, pin{fmt.Sprintf("%q:%d", path, i+1), match[1], match[2]})
			}
		}
		return nil
	})
	return pins, err
}

func verify(workflows fs.FS, repo string, load func(string) (map[string]string, error)) error {
	pins, err := findPins(workflows, repo)
	if err != nil {
		return err
	}
	var tags map[string]string
	var failures []error
	for _, p := range pins {
		if tags == nil && p.tag != "" {
			tags, err = load(repo)
			if err != nil {
				return err
			}
		}
		var problem string
		switch {
		case p.tag == "":
			problem = "add a version comment like '# vX.Y.Z'"
		case tags[p.tag] == "":
			problem = fmt.Sprintf("tag %s does not exist", p.tag)
		case tags[p.tag] != p.sha:
			problem = fmt.Sprintf("tag %s points at %s", p.tag, tags[p.tag])
		default:
			fmt.Printf("✓ %s@%.12s matches %s\n", repo, p.sha, p.tag)
			continue
		}
		failures = append(failures, fmt.Errorf("::error::%s: %s@%s: %s", p.location, repo, p.sha, problem))
	}
	fmt.Printf("Checked %d first-party pin(s) against %s tags.\n", len(pins), repo)
	return errors.Join(failures...)
}
