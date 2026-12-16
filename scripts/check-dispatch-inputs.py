#!/usr/bin/env python3
"""Fail if any workflow here that can be dispatched declares inputs.

Releases in other repositories start aggregate.yaml with a GitHub App token that has
actions: write on this repository, and that permission can dispatch any workflow here with any
inputs it declares.  A dispatch that changed what is published through an input would bypass
review, so no dispatchable workflow may take one.  A workflow that needs inputs is a design
change, with that reconsidered first.

Each workflow is read with a YAML parser, so a quoted key or a flow mapping is seen as GitHub
sees it.  YAML 1.1, which PyYAML follows, reads the bare key ``on`` as true, so both are looked
up.

Usage: check-dispatch-inputs.py [WORKFLOW...]  (default every workflow in .github/workflows)

Exits 1 naming each workflow that declares dispatch configuration, or if none of the workflows
can be dispatched at all, since that more likely means the reading went wrong than that the
aggregator lost its trigger.
"""

import sys
from pathlib import Path

import yaml


def dispatch_config(path: Path) -> tuple[bool, object]:
    """Return whether the workflow can be dispatched, and its workflow_dispatch value.

    Raises SystemExit naming the file if it cannot be read or parsed.
    """
    try:
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
    except (OSError, yaml.YAMLError) as exc:
        raise SystemExit(f"::error::reading {str(path)!r} failed: {exc}") from exc
    if not isinstance(document, dict):
        return False, None
    triggers = document.get("on", document.get(True))
    if isinstance(triggers, str):
        return triggers == "workflow_dispatch", None
    if isinstance(triggers, list):
        return "workflow_dispatch" in triggers, None
    if isinstance(triggers, dict) and "workflow_dispatch" in triggers:
        return True, triggers["workflow_dispatch"]
    return False, None


def main(argv: list[str]) -> int:
    """Check the named workflows, or every one here, and return the exit status."""
    paths = [Path(a) for a in argv] or sorted(
        [*Path(".github/workflows").glob("*.yaml"), *Path(".github/workflows").glob("*.yml")]
    )
    found = False
    bad = False
    for path in paths:
        if not path.is_file():
            print(f"::error::{str(path)!r} does not exist, so there is nothing to check", file=sys.stderr)
            return 1
        dispatchable, config = dispatch_config(path)
        found = found or dispatchable
        if config:
            print(
                f"::error file={path}::{path} can be dispatched with configuration {config!r}, which can only be"
                " inputs; the publish-artefact App's token can dispatch any workflow here with any inputs it"
                " declares, so none may take any",
                file=sys.stderr,
            )
            bad = True
    if not found:
        names = ", ".join(str(p) for p in paths)
        print(
            f"::error::found no workflow_dispatch trigger in {names}, so this check verified nothing",
            file=sys.stderr,
        )
        return 1
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
