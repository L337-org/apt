#!/usr/bin/env bash

# Tests scripts/check-dispatch-inputs.py against fixture workflows, so the guard that keeps a
# dispatch from carrying inputs is shown to refuse, not only to pass.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CHECK="$SCRIPT_DIR/check-dispatch-inputs.py"
failures=0

tmpdir=${TMPDIR:-/tmp}
root=$(mktemp -d "$tmpdir/test-check-dispatch-inputs.XXXXXX")
trap 'rm -rf "$root"' EXIT

# expect PASS|FAIL NAME, with the workflow's `on:` block on stdin.
expect() {
  local want=$1 name=$2
  local file="$root/$name.yaml"
  { echo "name: x"; cat; printf 'jobs:\n  a:\n    runs-on: ubuntu-latest\n'; } >"$file"
  if "$CHECK" "$file" >/dev/null 2>&1; then got=PASS; else got=FAIL; fi
  if [ "$got" = "$want" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: expected $want, got $got"
    failures=$((failures + 1))
  fi
}

expect PASS bare <<<$'on:\n  schedule:\n    - cron: "17 * * * *"\n  workflow_dispatch:\n\npermissions:\n  contents: write'
expect PASS last-key <<<$'on:\n  push:\n  workflow_dispatch:'
expect PASS commented <<<$'on:\n  workflow_dispatch:  # by hand\n  # inputs: would go here\npermissions: {}'
expect PASS empty-map <<<$'on:\n  workflow_dispatch: {}'
expect FAIL inputs <<<$'on:\n  workflow_dispatch:\n    inputs:\n      force:\n        type: boolean'
expect FAIL inline-inputs <<<$'on:\n  workflow_dispatch: {inputs: {force: {type: boolean}}}'
expect FAIL inputs-after-comment <<<$'on:\n  workflow_dispatch:\n    # why\n    inputs:\n      x: {}'
expect FAIL quoted-key <<<$'on:\n  "workflow_dispatch":\n    inputs:\n      x: {}'
expect FAIL quoted-on <<<$'"on":\n  workflow_dispatch:\n    inputs:\n      x: {}'
expect FAIL one-line-flow <<<$'on: {workflow_dispatch: {inputs: {x: {}}}}'
expect PASS list-form <<<$'on: [push, workflow_dispatch]'
expect PASS string-form <<<$'on: workflow_dispatch'
expect FAIL unparseable <<<$'on:\n  workflow_dispatch:\n    inputs: [unclosed'


# A workflow with no dispatch trigger at all must not read as a pass.
expect FAIL no-dispatch <<<$'on:\n  push:'

# One bad workflow among good ones fails the whole check.
printf 'on:\n  workflow_dispatch:\njobs: {}\n' >"$root/good.yaml"
printf 'on:\n  workflow_dispatch:\n    inputs:\n      x: {}\njobs: {}\n' >"$root/bad.yaml"
if "$CHECK" "$root/good.yaml" "$root/bad.yaml" >/dev/null 2>&1; then
  echo "FAIL one-bad-of-two: expected FAIL, got PASS"
  failures=$((failures + 1))
else
  echo "ok   one-bad-of-two"
fi

# The real workflows pass.
if (cd "$SCRIPT_DIR/.." && "$CHECK") >/dev/null 2>&1; then
  echo "ok   this-repository"
else
  echo "FAIL this-repository: the workflows here declare dispatch inputs"
  failures=$((failures + 1))
fi

if (( failures > 0 )); then
  echo "$failures case(s) failed" >&2
  exit 1
fi
