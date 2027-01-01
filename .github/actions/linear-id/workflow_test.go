package main

import (
	"maps"
	"os"
	"slices"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

func readYAML(t *testing.T, path string, dst any) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := yaml.Unmarshal(data, dst); err != nil {
		t.Fatal(err)
	}
	return string(data)
}

type step struct {
	ID, Uses, Run string
	With, Env     map[string]string
}

func TestWorkflow(t *testing.T) {
	var workflow struct {
		On map[string]struct {
			Inputs map[string]struct{ Default string }
		}
		Jobs map[string]struct {
			Name        string
			Permissions map[string]string
			Steps       []step
		}
	}
	readYAML(t, "../../workflows/linear-id-required.yml", &workflow)
	job := workflow.Jobs["check"]
	if job.Name != "Linear issue id" || !maps.Equal(job.Permissions, map[string]string{"contents": "read"}) {
		t.Fatalf("unexpected check name or permissions: %q %v", job.Name, job.Permissions)
	}
	inputs := workflow.On["workflow_call"].Inputs
	if got := inputs["exempt-authors"].Default; got != "dependabot[bot]" {
		t.Errorf("unexpected default exemptions %q", got)
	}
	t.Run("references", func(t *testing.T) { testReferences(t, inputs["team-keys"].Default) })
	i := slices.IndexFunc(job.Steps, func(s step) bool { return s.ID == "check" })
	if i < 0 {
		t.Fatal("missing Linear check")
	}
	check := job.Steps[i]
	if !strings.HasPrefix(check.Uses, "praetorian-inc/public-workflows/.github/actions/linear-id@") ||
		!maps.Equal(check.With, map[string]string{
			"team-keys":      "${{ inputs.team-keys }}",
			"exempt-authors": "${{ inputs.exempt-authors }}",
		}) {
		t.Errorf("check must pass both workflow inputs to the Linear action: %+v", check)
	}
}

func TestAction(t *testing.T) {
	var action struct{ Runs struct{ Steps []step } }
	readYAML(t, "action.yml", &action)
	if len(action.Runs.Steps) != 1 || action.Runs.Steps[0].Run != "go run ." {
		t.Fatal("expected the action to invoke the Go check directly")
	}
	env := action.Runs.Steps[0].Env
	for key, want := range map[string]string{
		"BRANCH":         "${{ github.event.pull_request.head.ref }}",
		"TITLE":          "${{ github.event.pull_request.title }}",
		"BODY":           "${{ github.event.pull_request.body }}",
		"AUTHOR":         "${{ github.event.pull_request.user.login }}",
		"TEAM_KEYS":      "${{ inputs.team-keys }}",
		"EXEMPT_AUTHORS": "${{ inputs.exempt-authors }}",
		"GOTOOLCHAIN":    "local",
		"GOPROXY":        "off",
		"GOWORK":         "off",
	} {
		if env[key] != want {
			t.Errorf("%s = %q, want %q", key, env[key], want)
		}
	}
}

func TestOrgGate(t *testing.T) {
	var gate struct {
		On   map[string]any
		Jobs map[string]struct{ If, Uses string }
	}
	raw := readYAML(t, "../../workflows/linear-id-org-gate.yml", &gate)
	_, pr := gate.On["pull_request"]
	_, queue := gate.On["merge_group"]
	if len(gate.On) != 2 || !pr || !queue {
		t.Errorf("unexpected organization triggers: %v", gate.On)
	}
	job := gate.Jobs["linear-issue"]
	const condition = "github.event_name == 'pull_request' && (github.event.pull_request.head.repo.full_name == github.repository || github.event.repository.visibility != 'public')"
	const pin = "praetorian-inc/public-workflows/.github/workflows/linear-id-required.yml@5bd9fb8ff2f4d1ebffcab2bda159ba84b6d0e371"
	if len(gate.Jobs) != 1 || job.If != condition || job.Uses != pin || !strings.Contains(raw, pin+"  # v2.22.10") {
		t.Errorf("unexpected organization exemption or workflow pin: %+v", gate.Jobs)
	}
}
