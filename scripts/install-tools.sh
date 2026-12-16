#!/usr/bin/env bash
#
# Installs packages from Ubuntu on a GitHub runner.
#
# Usage: scripts/install-tools.sh <package>...
#
# The runner also lists Microsoft's package server, and `apt-get update` fails if any server listed
# refuses it.  Nothing here comes from there, so only Ubuntu's own lists are read.

set -euo pipefail

(($# > 0)) || { echo "usage: install-tools.sh <package>..." >&2; exit 2; }
readonly UBUNTU=/etc/apt/sources.list.d/ubuntu.sources
# Without it, apt would read no list at all and not say so.
[ -s "$UBUNTU" ] || { echo "::error::install-tools: $UBUNTU is missing, so Ubuntu's package servers are not known" >&2; exit 1; }

sudo apt-get -o "Dir::Etc::sourcelist=$UBUNTU" -o Dir::Etc::sourceparts=/dev/null update
sudo apt-get install -y "$@"
