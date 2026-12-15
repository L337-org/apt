#!/usr/bin/env bash

# Fails if any workflow here that can be dispatched declares inputs.
#
# Releases in other repositories start aggregate.yaml with a GitHub App token that has
# actions: write on this repository.  That permission can dispatch any workflow here with any
# inputs it declares, so the claim that a leaked key cannot change what is published holds only
# while no dispatchable workflow takes inputs.  A workflow that needs them is a design change,
# with that claim reconsidered first.
#
# Usage: check-dispatch-inputs.sh [WORKFLOW...]  (default every workflow in .github/workflows)

set -euo pipefail

if (( $# == 0 )); then
  shopt -s nullglob
  set -- .github/workflows/*.yaml .github/workflows/*.yml
  shopt -u nullglob
fi

found=0
bad=0
for workflow in "$@"; do
  if [ ! -f "$workflow" ]; then
    echo "::error::$workflow does not exist, so there is nothing to check" >&2
    exit 1
  fi
  # Each `workflow_dispatch` key: anything after its colon, or a more indented line under it,
  # is configuration, and the only configuration it takes is inputs.
  result=$(awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    open {
      if (indent($0) > key_indent) { print key_line; open = 0; next }
      open = 0
    }
    /^[[:space:]]*workflow_dispatch[[:space:]]*:/ {
      found = 1
      rest = $0
      sub(/^[[:space:]]*workflow_dispatch[[:space:]]*:[[:space:]]*/, "", rest)
      sub(/[[:space:]]*#.*/, "", rest)
      if (rest != "" && rest != "{}" && rest != "null" && rest != "~") { print NR; next }
      open = 1; key_indent = indent($0); key_line = NR
    }
    END { print (found ? "found" : "none") }
  ' "$workflow")
  [ "$(tail -n1 <<<"$result")" = found ] && found=1
  while read -r line; do
    [[ "$line" =~ ^[0-9]+$ ]] || continue
    echo "::error file=$workflow,line=$line::$workflow can be dispatched with configuration, which can only be inputs; the apt-publish App's token can dispatch any workflow here with any inputs it declares, so none may take any" >&2
    bad=1
  done <<<"$result"
done

if (( found == 0 )); then
  # aggregate.yaml has a workflow_dispatch trigger; finding none means the pattern stopped
  # matching, which must not read as a pass.
  echo "::error::Found no workflow_dispatch trigger in $*, so this check verified nothing" >&2
  exit 1
fi
exit "$bad"
