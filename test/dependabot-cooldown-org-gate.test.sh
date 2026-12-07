#!/usr/bin/env bash
# Tests for .github/workflows/dependabot-cooldown-org-gate.yml (ENG-12231).
# The step's real `run:` body is extracted from the workflow and run in a temporary tree.
# Needs python3 with PyYAML, and yq v4 (mikefarah), which the step itself calls.
set -uo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# DEPENDABOT_GATE_WORKFLOW points the suite at another copy (used to mutation-test it).
WORKFLOW="${DEPENDABOT_GATE_WORKFLOW:-$REPO_ROOT/.github/workflows/dependabot-cooldown-org-gate.yml}"

WORKDIR="$(mktemp -d)" || { echo "ERROR: mktemp failed" >&2; exit 1; }
trap 'rm -rf -- "$WORKDIR"' EXIT

PASS=0 FAIL=0
ok()  { printf '  \033[32mPASS\033[0m  %s\n' "$1"; PASS=$((PASS + 1)); }
bad() {
  printf '  \033[31mFAIL\033[0m  %s\n          expected: [%s]\n          actual:   [%s]\n' "$1" "$2" "$3"
  FAIL=$((FAIL + 1))
}

command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 is required" >&2; exit 1; }
case "$(yq --version 2>/dev/null)" in
  *mikefarah*"version v4."*) ;;
  *) echo "ERROR: yq v4 (mikefarah) is required on PATH; the step under test calls it" >&2; exit 1 ;;
esac

python3 - "$WORKFLOW" "$WORKDIR" "$REPO_ROOT/README.md" > "$WORKDIR/static.tsv" <<'PY' || { echo "ERROR: static extraction failed" >&2; exit 1; }
import pathlib
import re
import sys

import yaml

wf = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
out = pathlib.Path(sys.argv[2])

def check(name, actual, expected):
    print("\t".join(["PASS" if actual == expected else "FAIL", name, repr(expected), repr(actual)]))

job = (wf.get("jobs") or {}).get("dependabot-cooldown") or {}
steps = job.get("steps") or []
body = next((s.get("run") or "" for s in steps if s.get("id") == "check"), "")
# PyYAML reads the bare `on:` key as the boolean True.
check("triggers are pull_request and merge_group, unfiltered", wf.get("on", wf.get(True)),
      {"pull_request": None, "merge_group": None})
check("top-level permissions are contents: read", wf.get("permissions"), {"contents": "read"})
check("job permissions are contents: read", job.get("permissions"), {"contents": "read"})
check("job has no if:", "if" in job, False)
check("checkout sets persist-credentials: false",
      [(s.get("with") or {}).get("persist-credentials") for s in steps
       if str(s.get("uses")).startswith("actions/checkout@")], [False])
check("run body holds no ${{", "${{" in body, False)
(out / "check.sh").write_text(body)

block = re.search(r"^### Reference `\.github/dependabot\.yml` block\n.*?^```yaml\n(.*?)^```",
                  pathlib.Path(sys.argv[3]).read_text(encoding="utf-8"), re.M | re.S)
reference = "version: 2\nupdates:\n" + (block.group(1) if block else "")
check("README reference block holds update entries", bool(yaml.safe_load(reference).get("updates")), True)
(out / "reference.yml").write_text(reference)
PY

while IFS=$'\t' read -r verdict name exp act; do
  if [ "$verdict" = "PASS" ]; then ok "$name"; else bad "$name" "$exp" "$act"; fi
done < "$WORKDIR/static.tsv"
[ -s "$WORKDIR/check.sh" ] || { echo "ERROR: no step with id: check in $WORKFLOW" >&2; exit 1; }

# t <name> <exit code> <files under .github/workflows> <Dependabot file name> <its content>
#   <must print, one per line> [must not print]
t() {
  local tree="$WORKDIR/tree" out rc why="" s
  rm -rf -- "$tree" && mkdir -p "$tree/.github"
  for s in $3; do
    mkdir -p "$(dirname "$tree/.github/workflows/$s")" && : > "$tree/.github/workflows/$s"
  done
  [ -z "$4" ] || printf '%s\n' "$5" > "$tree/.github/$4"
  out="$(cd "$tree" && env -i PATH="$PATH" bash -e "$WORKDIR/check.sh" 2>&1)"
  rc=$?
  [ "$rc" -eq "$2" ] || why="exit $rc; "
  while IFS= read -r s; do
    case "$out" in *"$s"*) ;; *) why="${why}missing: $s; " ;; esac
  done <<<"$6"
  if [ -n "${7:-}" ]; then case "$out" in *"$7"*) why="${why}unexpected: $7; " ;; esac; fi
  if [ -z "$why" ]; then ok "$1"; else bad "$1" "exit $2, printing: $6" "${why}output: $out"; fi
}

NL=$'\n'
H=$'version: 2\nupdates:'
E=$'\n  - package-ecosystem: "npm"\n    directory: "/"'
C=$'\n    cooldown:'
D6="$C"$'\n      default-days: 6'
D7="$C"$'\n      default-days: 7'
S=$'\n      semver-'
AT3='::error file=.github/dependabot.yml,line=3::Entry 1 of updates (line 3)'
LINK='README.md#reference-githubdependabotyml-block'
NOFILE='::error::This repository has workflow files and no .github/dependabot.yml.'
UNREAD='::error file=.github/dependabot.yml::Could not read the update entries in this file.'

t "the README reference block passes" 0 ci.yml dependabot.yml "$(cat "$WORKDIR/reference.yml")" ""
t "no cooldown fails, naming file, line, fix and README section" 1 ci.yml dependabot.yml "$H$E" \
  "$AT3${NL}'cooldown:'${NL}'default-days: 7'${NL}$LINK"
t "default-days: 6 fails" 1 ci.yml dependabot.yml "$H$E$D6" "$AT3"
t "cooldown with no default-days fails" 1 ci.yml dependabot.yml "$H$E$C${S}major-days: 30" "$AT3"
t "a semver key under 7 fails; an entry whose semver keys are 7 or more is not named" 1 ci.yml dependabot.yml \
  "$H$E$D7${S}patch-days: 3$E$D7${S}major-days: 30${S}minor-days: 7" "$AT3" "line=8"
t "a quoted default-days: \"7\" fails with the entry message" 1 ci.yml dependabot.yml \
  "$H$E$C"$'\n      default-days: "7"' "$AT3"
t "three entries, two failing, below comments and ---: both real lines named, not the passing one" 1 ci.yml \
  dependabot.yml $'# one\n# two\n\n---\n'"$H$E$E$D7$E$D6" "line=7::Entry 1 of${NL}line=13::Entry 3 of" "line=9"
t "the same failing file spelled dependabot.yaml fails" 1 ci.yml dependabot.yaml "$H$E" \
  "::error file=.github/dependabot.yaml,line=3::Entry 1 of updates"
t "a Dependabot file with updates: [] passes" 0 ci.yml dependabot.yml $'version: 2\nupdates: []' ""
t "a workflow file and no Dependabot file fails" 1 ci.yml "" "" "$NOFILE${NL}$LINK"
t "a workflow file spelled .yaml and no Dependabot file fails" 1 ci.yaml "" "" "$NOFILE"
t "no Dependabot file and no .github/workflows passes" 0 "" "" "" ""
t "no Dependabot file, only README.md and sub/x.yml under workflows, passes" 0 "README.md sub/x.yml" "" "" ""
t "no workflow files and a failing Dependabot file fails" 1 "" dependabot.yml "$H$E" "$AT3"
t "a Dependabot file that is not valid YAML fails" 1 ci.yml dependabot.yml "updates: [" "$UNREAD"
t "a Dependabot file holding only version: 2 fails" 1 ci.yml dependabot.yml "version: 2" "$UNREAD"

printf '\n  passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
