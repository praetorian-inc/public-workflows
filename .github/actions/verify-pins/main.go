package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"net/url"
	"os"
	"os/exec"
	"path"
	"strings"

	"go.yaml.in/yaml/v3"
)

func main() {
	repo := flag.String("repo", "praetorian-inc/public-workflows", "owner/repository whose pins to verify")
	dir := flag.String("workflows", ".github/workflows", "caller workflow directory")
	flag.Parse()
	endpoint := url.URL{Path: "repos/" + *repo + "/tags", RawQuery: "per_page=100"}
	cmd := exec.Command("gh", "api", "--paginate", endpoint.String())
	cmd.Stderr = os.Stderr
	if err := verify(os.DirFS(*dir), *repo, cmd.Output); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

type pin struct {
	where, sha, tag string
}

func verify(workflows fs.FS, repo string, listTags func() ([]byte, error)) error {
	if !fs.ValidPath(repo) || strings.Count(repo, "/") != 1 {
		return fmt.Errorf("expected owner/repository, got %q", repo)
	}
	pins, failures, err := readPins(workflows, repo)
	if err != nil {
		return err
	}
	defer fmt.Printf("Checked %d first-party pin(s) against %s tags.\n", len(pins)+len(failures), repo)
	if len(pins) == 0 {
		return errors.Join(failures...)
	}
	tags, err := readTags(listTags)
	if err != nil {
		return errors.Join(append(failures, err)...)
	}
	for _, p := range pins {
		sha := tags[p.tag]
		switch {
		case sha == "":
			failures = append(failures, fmt.Errorf("%s: tag %s does not exist", p.where, p.tag))
		case sha != p.sha:
			failures = append(failures, fmt.Errorf("%s: tag %s points at %s", p.where, p.tag, sha))
		default:
			fmt.Printf("✓ %s@%.12s matches %s\n", repo, p.sha, p.tag)
		}
	}
	return errors.Join(failures...)
}

// GitHub lists the commit for both lightweight and annotated tags.
func readTags(listTags func() ([]byte, error)) (map[string]string, error) {
	out, err := listTags()
	if err != nil {
		return nil, fmt.Errorf("list tags: %w", err)
	}
	var tags []struct {
		Name   string
		Commit struct{ SHA string }
	}
	if err := json.Unmarshal(out, &tags); err != nil {
		return nil, fmt.Errorf("decode tags: %w", err)
	}
	commits := make(map[string]string, len(tags))
	for _, tag := range tags {
		commits[tag.Name] = tag.Commit.SHA
	}
	return commits, nil
}

func readPins(workflows fs.FS, repo string) (pins []pin, missing []error, err error) {
	entries, err := fs.ReadDir(workflows, ".")
	if err != nil {
		return nil, nil, err
	}
	add := func(file string, use yaml.Node) {
		ref, ok := strings.CutPrefix(use.Value, repo+"/")
		action, sha, _ := strings.Cut(ref, "@")
		if !ok || action == "" || len(sha) != 40 {
			return
		}
		if _, err := hex.DecodeString(sha); err != nil {
			return
		}
		where := fmt.Sprintf("::error::%q:%d: %s@%s", file, use.Line, repo, sha)
		fields := strings.Fields(strings.TrimPrefix(use.LineComment, "#"))
		if len(fields) == 0 {
			missing = append(missing, fmt.Errorf("%s: add a version comment like '# vX.Y.Z'", where))
			return
		}
		pins = append(pins, pin{where, sha, fields[0]})
	}

	for _, entry := range entries {
		file := entry.Name()
		ext := path.Ext(file)
		if !entry.Type().IsRegular() || (ext != ".yml" && ext != ".yaml") {
			continue
		}
		data, err := fs.ReadFile(workflows, file)
		if err != nil {
			return nil, nil, err
		}
		var workflow struct {
			Jobs map[string]struct {
				Uses  yaml.Node
				Steps []struct{ Uses yaml.Node }
			}
		}
		if err := yaml.Unmarshal(data, &workflow); err != nil {
			return nil, nil, fmt.Errorf("%s: %w", file, err)
		}
		for _, job := range workflow.Jobs {
			add(file, job.Uses)
			for _, step := range job.Steps {
				add(file, step.Uses)
			}
		}
	}
	return pins, missing, nil
}
