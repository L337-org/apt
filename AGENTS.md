# AGENTS.md

The shared instruction file for this repository. Every assistant reads this one; `CLAUDE.md` and
`.github/copilot-instructions.md` are pointers to it.

## Read these before changing the matching area

Each note holds the reasoning behind a part of the pipeline whose failure modes are silent. These
are not optional background.

| Before changing | Read |
|---|---|
| anything under `.github/workflows/` | [architecture/ci.md](architecture/ci.md) |
| `scripts/build-index.sh`, `scripts/detect-changes.sh`, `templates/` | [architecture/indexing.md](architecture/indexing.md) |
| `scripts/sync-debs.py` or the prune guard | [architecture/sync.md](architecture/sync.md) |
| any `scripts/test-*.sh` suite | [architecture/testing.md](architecture/testing.md) |

## Project Overview

`apt` owns the flat APT (Debian package) repositories served at <https://apt.l337.org/> — full
releases at the root, pre-releases at `testing/` — the
`gh-pages` branch, published via GitHub Pages with a custom domain (`templates/CNAME`). It has no
application code: scheduled workflows, a small Python/Bash `scripts/` set, a `repos.yaml`
config listing which org repos contribute packages, and the static files (`templates/`) copied
into the published branch. It exists so every L337-org project that ships a `.deb` can be
installed from one `apt` source line, with a second for pre-releases, instead of each project
running its own repository infrastructure.

## Architecture

### Design: single-writer, pull-based aggregation

The aggregator *pulls* `.deb` release assets from other repos rather than having them push here.
Release assets on public repos are anonymously downloadable, so **no credential that can write here
exists outside this repository** — producing projects never push to this repo, and this repo
pushes only to its own `gh-pages` with its own default `GITHUB_TOKEN`.  Their releases start
`aggregate.yaml` with a token from the `publish-artefact` GitHub App that can start a workflow here
but not push.  The signing keys are secrets of the `publish` environment, which only `main` may use,
and no workflow here that can be dispatched may take inputs (`scripts/check-dispatch-inputs.py`);
the README's *Starting a run from a release* says why both matter and covers the App. Onboarding a
new project: attach a `.deb` to its GitHub Release, add one entry to `repos.yaml`, and, if its
releases are to start the aggregator, the README's third onboarding step.

### `repos.yaml`

The only mutable config: a list of entries, one per producing project, each naming a `repo` and
optionally setting `keep_last_n` and `keep_last_n_testing`, the windows for full releases and
pre-releases (a default applies when one is omitted).
Adding a project here (after it attaches a `.deb` to its own releases) is the only onboarding step in
this repository — no code change required.

## Keys

Two GPG keys, deliberately independent trust domains and rotation cycles:

- **APT package signing** (`APT_GPG_PRIVATE_KEY` secret) signs the package index
  (`Release.gpg`/`InRelease`) so `apt` clients can verify packages they install. Its public half is
  what's published as `templates/l337-apt.gpg`/`send-to-influx.gpg`.
- **CI commit signing** (`CI_COMMIT_SIGNING_KEY` secret) signs the git commit pushed to
  `gh-pages`, required by that branch's ruleset (`required_signatures`). Its public half is
  registered to the maintainer's own GitHub account, not published in this repo.

Never assume either secret's value; both are opaque to this repo's own code and only ever touched
by `gpg --import` inside `aggregate.yaml`, guarded so a no-op hourly run never imports either key
at all.

## Conventions

- No unit test framework - the `scripts/test-*.sh` set is the tests, run directly by
  `premerge.yaml`, not through a runner. They need bash, plus git for `test-detect-changes.sh`
  and python3 with PyYAML for `test-sync-debs.sh`, so they run on a developer machine unchanged.
- Every third-party GitHub Action `uses:` must be pinned to a 40-hex commit SHA (`action-pins`
  job enforces it); Dependabot (`.github/dependabot.yml`, weekly, grouped into one PR) bumps the
  SHA and its trailing `# vX.Y.Z` comment.  `L337-org/github-workflows` is the exception, at its
  major-version tag, except in `aggregate.yaml` (`architecture/ci.md`).
- Bash scripts run under `set -euo pipefail`; comments in the workflows and scripts carry the
  *why* for non-obvious steps (change-detection edge cases, key isolation, reproducibility
  quirks) — read them before changing behaviour, and extend them rather than paraphrasing when
  editing nearby code.

## Python and shell style

`scripts/*.py` is linted and formatted by `ruff` and type-checked by `mypy`; `scripts/*.sh` is
linted by `shellcheck`. All four are required checks. `ruff.toml` holds the configuration and
`requirements-dev.txt` pins the versions, so what you run locally is what CI runs. shellcheck is
preinstalled on the runner image and so is not pinned.

**Docstrings are Google style** - `Args:` and `Returns:` sections, capitalised, with the type in
the entry because this code carries no annotations. `ruff`'s pydocstyle rules enforce it.

The repository-hygiene and action-pins checks do not live here: `premerge.yaml` runs the shared
copies from `L337-org/github-workflows`, at its major-version tag. That repository's README says
what they check and how to run the hygiene check locally at that version.

**`sync-debs.py` will not follow a download URL that is not an https github.com one**, because
that URL arrives in an API response body rather than from configuration here. `--allow-file-urls`
relaxes that for the offline test suite only, and says so at WARNING when it is set. Do not use
it in CI or in production: with it on, a download URL naming any readable local path gets
published into the archive.

<!-- BEGIN GENERATED -->
## Read these when they apply

- Read `.agents/policy/review-context.md` always - these apply to every activity.
- Read `.agents/policy/testing.md` when writing or running tests, or adding behaviour that needs them.
- Read `.agents/policy/architecture.md` when changing module structure, public surface, docstrings, generated files, deprecation, or log levels.

<!-- END GENERATED -->
