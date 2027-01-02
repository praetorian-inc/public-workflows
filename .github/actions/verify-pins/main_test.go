package main

import (
	"errors"
	"strings"
	"testing"
	"testing/fstest"
)

const sha = "0c602372f3d0d038912dd08e159ecc83954a4995"

func TestFirstPartyPins(t *testing.T) {
	const workflow = `jobs:
  build:
    uses: "acme/ci.tools/.github/workflows/build.yml@SHA" # v2.9.3 # release
  test:
    steps:
      - uses: 'acme/ci.tools/check@SHA' # v2.9.3
      - uses: third/party/check@SHA
      - uses: acme/ciXtools/check@SHA
      - uses: acme/ci.tools/check@main
      # - uses: acme/ci.tools/check@SHA
`
	workflows := fstest.MapFS{"ci.yml": {Data: []byte(strings.ReplaceAll(workflow, "SHA", sha))}}
	var calls int
	err := verify(workflows, "acme/ci.tools", func(repo string) (map[string]string, error) {
		calls++
		if repo != "acme/ci.tools" {
			t.Fatalf("unexpected repository %q", repo)
		}
		return map[string]string{"v2.9.3": sha}, nil
	})
	if err != nil || calls != 1 {
		t.Fatalf("expected one successful tag lookup, got %d, %v", calls, err)
	}
}

func TestReportAllIncorrectPins(t *testing.T) {
	workflows := fstest.MapFS{
		"a.yml":  {Data: []byte("uses: 'org/ci/a@" + sha + "'\n- uses: \"org/ci/b@" + sha + "\" # v9.xxx # v2.9.3")},
		"b.yaml": {Data: []byte("uses: org/ci/c@" + sha + " # v2.9.4")},
	}
	err := verify(workflows, "org/ci", func(string) (map[string]string, error) {
		return map[string]string{"v2.9.3": sha, "v2.9.4": "f970d6f759e1d18e547c7211d387213abcbfe68b"}, nil
	})
	if err == nil {
		t.Fatal("accepted incorrect pins")
	}
	for _, want := range []string{
		`"a.yml":1: org/ci@` + sha + ": add a version comment",
		`"a.yml":2: org/ci@` + sha + ": tag v9.xxx does not exist",
		`"b.yaml":1: org/ci@` + sha + ": tag v2.9.4 points at f970d6f",
	} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("missing %q in %v", want, err)
		}
	}
}

func TestTagLookupFailure(t *testing.T) {
	unavailable := errors.New("GitHub unavailable")
	load := func(string) (map[string]string, error) { return nil, unavailable }
	workflows := fstest.MapFS{"ci.yml": {Data: []byte("uses: org/ci/a@" + sha + " # v2.9.3")}}
	if err := verify(workflows, "org/other", load); err != nil {
		t.Fatalf("unrelated pin needs no API call: %v", err)
	}
	if err := verify(workflows, "org/ci", load); !errors.Is(err, unavailable) {
		t.Fatalf("expected GitHub error, got %v", err)
	}
}
