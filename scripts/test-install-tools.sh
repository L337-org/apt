#!/usr/bin/env bash
#
# Tests that install-tools.sh works while another package server does not.  It changes the system's
# package sources while it runs, so it is for a GitHub runner or a container.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
readonly BROKEN=/etc/apt/sources.list.d/test-install-tools.list
empty="$(mktemp -d)"
chmod 755 "$empty"
echo "deb file:$empty ./" | sudo tee "$BROKEN" >/dev/null
trap 'sudo rm -- "$BROKEN"' EXIT

# Otherwise the test below would prove nothing.
if sudo apt-get update >/dev/null 2>&1; then
  echo "FAILED: the broken source does not stop a plain apt-get update" >&2
  exit 1
fi
# One that is not there already, so that it has to be fetched.
if command -v hello >/dev/null; then
  echo "FAILED: hello is installed already, so installing it would prove nothing" >&2
  exit 1
fi
"$here/install-tools.sh" hello
hello >/dev/null
echo "ok: a package is installed while another server is broken"

if out="$("$here/install-tools.sh" 2>&1)" || [[ "$out" != usage:* ]]; then
  echo "FAILED: no package named: $out" >&2
  exit 1
fi
echo "ok: naming no package is refused"
