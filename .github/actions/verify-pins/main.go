package main

import (
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"regexp"
	"strings"

	"go.yaml.in/yaml/v3"
)

func main() {
	repo := flag.String("repo", "praetorian-inc/public-workflows", "owner/repository whose pins to verify")
	dir := flag.String("workflows", ".github/workflows", "caller workflow directory")
	flag.Parse()
	// The tags API returns the commit for both lightweight and annotated tags.
	cmd := exec.Command("gh", "api", "--paginate", "repos/"+*repo+"/tags?per_page=100", "--jq", ".[] | [.name, .commit.sha] | @tsv")
	cmd.Stderr = os.Stderr
	if err := verify(os.DirFS(*dir), *repo, cmd.Output); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func verify(workflows fs.FS, repo string, listTags func() ([]byte, error)) error {
	if !regexp.MustCompile(`^[\w.-]+/[\w.-]+$`).MatchString(repo) {
		return fmt.Errorf("expected owner/repository, got %q", repo)
	}
	pin := regexp.MustCompile(`^` + regexp.QuoteMeta(repo) + `/[^@]+@([[:xdigit:]]{40})$`)
	tagName := regexp.MustCompile(`^[\w./+-]+`)
	var tags map[string]string
	var lookupErr error
	var failures []error
	checked := 0
	err := walkUses(workflows, func(file string, use yaml.Node) {
		match := pin.FindStringSubmatch(use.Value)
		if match == nil {
			return
		}
		checked++
		sha := match[1]
		tag := tagName.FindString(strings.TrimSpace(strings.TrimPrefix(use.LineComment, "#")))
		if tag != "" && tags == nil && lookupErr == nil {
			tags, lookupErr = readTags(listTags)
		}
		where := fmt.Sprintf("::error::%q:%d: %s@%s", file, use.Line, repo, sha)
		switch {
		case tag == "":
			failures = append(failures, fmt.Errorf("%s: add a version comment like '# vX.Y.Z'", where))
		case lookupErr != nil:
			return
		case tags[tag] == "":
			failures = append(failures, fmt.Errorf("%s: tag %s does not exist", where, tag))
		case tags[tag] != sha:
			failures = append(failures, fmt.Errorf("%s: tag %s points at %s", where, tag, tags[tag]))
		default:
			fmt.Printf("✓ %s@%.12s matches %s\n", repo, sha, tag)
		}
	})
	fmt.Printf("Checked %d first-party pin(s) against %s tags.\n", checked, repo)
	return errors.Join(append(failures, lookupErr, err)...)
}

func readTags(listTags func() ([]byte, error)) (map[string]string, error) {
	out, err := listTags()
	if err != nil {
		return nil, fmt.Errorf("list tags: %w", err)
	}
	tags := make(map[string]string)
	for line := range strings.Lines(string(out)) {
		tag, sha, _ := strings.Cut(strings.TrimSpace(line), "\t")
		tags[tag] = sha
	}
	return tags, nil
}

func walkUses(workflows fs.FS, check func(string, yaml.Node)) error {
	return fs.WalkDir(workflows, ".", func(file string, entry fs.DirEntry, err error) error {
		if err != nil || !entry.Type().IsRegular() || (path.Ext(file) != ".yml" && path.Ext(file) != ".yaml") {
			return err
		}
		data, err := fs.ReadFile(workflows, file)
		if err != nil {
			return err
		}
		var workflow struct {
			Jobs map[string]struct {
				Uses  yaml.Node
				Steps []struct{ Uses yaml.Node }
			}
		}
		if err := yaml.Unmarshal(data, &workflow); err != nil {
			return fmt.Errorf("%s: %w", file, err)
		}
		for _, job := range workflow.Jobs {
			check(file, job.Uses)
			for _, step := range job.Steps {
				check(file, step.Uses)
			}
		}
		return nil
	})
}
