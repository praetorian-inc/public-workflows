package main

import (
	"errors"
	"strings"
	"testing"
	"testing/fstest"
)

const sha = "0c602372f3d0d038912dd08e159ecc83954a4995"

const tags = `[
  {"name":"v2.9.3","commit":{"sha":"` + sha + `"}},
  {"name":"v2.9.4","commit":{"sha":"f970d6f759e1d18e547c7211d387213abcbfe68b"}}
]`

func TestWorkflowPins(t *testing.T) {
	const workflow = `jobs:
  build:
    uses: "acme/ci.tools/.github/workflows/build.yml@SHA" # v2.9.3 # note
  test:
    steps:
      - uses: 'acme/ci.tools/check@SHA' # v2.9.3
      - uses: third/party/check@SHA
      - uses: acme/ciXtools/check@SHA
      - uses: acme/ci.tools/check@main
      - uses: acme/ci.tools/check@0c602372f3d0d038912dd08e159ecc83954a499z
      # - uses: acme/ci.tools/check@SHA
      - run: |
          uses: acme/ci.tools/example@SHA
`
	files := fstest.MapFS{
		"ci.yml":            {Data: []byte(strings.ReplaceAll(workflow, "SHA", sha))},
		"fixtures/jobs.yml": {Data: []byte("jobs: {nightly: [lint, tests]}")},
	}
	calls := 0
	err := verify(files, "acme/ci.tools", func() ([]byte, error) {
		calls++
		return []byte(tags), nil
	})
	if err != nil || calls != 1 {
		t.Fatalf("expected one successful lookup, got %d, %v", calls, err)
	}
}

func TestInvalidWorkflow(t *testing.T) {
	files := fstest.MapFS{"broken.yml": {Data: []byte("jobs: [")}}
	_, _, err := readPins(files, "org/ci")
	if err == nil || !strings.Contains(err.Error(), "broken.yml") {
		t.Fatalf("expected a parse error naming the broken workflow, got %v", err)
	}
}

func TestPinDiagnostics(t *testing.T) {
	files := fstest.MapFS{
		"a.yml": {Data: []byte(`jobs:
  build:
    uses: 'org/ci/build@` + sha + `'`)},
		"b.yaml": {Data: []byte(`jobs:
  test:
    steps:
      - uses: org/ci/b@` + sha + ` # v9.xxx # v2.9.3
      - uses: org/ci/c@` + sha + ` # v2.9.4`)},
	}
	err := verify(files, "org/ci", func() ([]byte, error) {
		return []byte(tags), nil
	})
	for _, want := range []string{
		`"a.yml":3: org/ci@` + sha + ": add a version comment",
		`"b.yaml":4: org/ci@` + sha + ": tag v9.xxx does not exist",
		`"b.yaml":5: org/ci@` + sha + ": tag v2.9.4 points at f970d6f",
	} {
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("missing %q in %v", want, err)
		}
	}

	unavailable := errors.New("GitHub unavailable")
	fail := func() ([]byte, error) { return nil, unavailable }
	if err := verify(files, "org/other", fail); err != nil {
		t.Fatalf("unrelated pins need no API: %v", err)
	}
	err = verify(files, "org/ci", fail)
	if !errors.Is(err, unavailable) || !strings.Contains(err.Error(), "add a version comment") || strings.Contains(err.Error(), "does not exist") {
		t.Fatalf("expected both missing comment and lookup error: %v", err)
	}
}
