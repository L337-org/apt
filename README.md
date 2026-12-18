# L337-org APT repository

This repo owns the flat APT repositories served at **<https://apt.l337.org/>** (its `gh-pages`
branch, via GitHub Pages with a custom domain): full releases at the root, and pre-releases at
**<https://apt.l337.org/testing/>**, for those who opt in.

## Design: single-writer, pull-based aggregation

`.github/workflows/aggregate.yaml` runs when a producing project's release starts it, hourly as a
fallback, and on demand via *Run workflow*. Each run:

1. Reads `repos.yaml` and, for each listed project, takes the newest `keep_last_n` full releases
   and the newest `keep_last_n_testing` releases marked pre-release that carry a `.deb` asset. Release assets on public repos are anonymously
   downloadable, so **no credential that can write here exists outside this repository** -
   producing projects never push here, and this workflow pushes only to its own `gh-pages` with
   its own `GITHUB_TOKEN`.  The one credential they hold can start this workflow but not push
   (below).
2. Downloads missing `.deb`s, full releases to the root and pre-releases to `testing/`, prunes
   ones that fell out of their window, and copies in the static files from `templates/` (`CNAME`,
   `index.html`, `README.md`, the public keyrings).
3. If nothing changed, stops - hourly runs between releases are no-ops with no commit.
4. Otherwise regenerates each directory's `Packages`/`Release`, signs them with the APT key
   (`APT_GPG_PRIVATE_KEY` secret), and pushes a signed commit (`CI_COMMIT_SIGNING_KEY` secret;
   the `gh-pages` ruleset requires verified signatures).

## How we know the channel works

`.github/workflows/channel-install.yaml` runs daily and installs from the published channel in a
clean Debian container, using exactly the commands documented below: every package in the main
repository, then every package in `testing/` once its source line is added. It checks that the
version apt actually installs is the version the index advertised, which is what would catch the
channel serving something other than what it claims. Upgrade testing lives with each package's
own repository rather than here, since upgrading exercises that package's maintainer scripts.

A failed run of either workflow, whether a schedule, a release or a person started it, or a failed run
of the checks or the code review on a push to `main` or a pull request, is posted to Slack by
`.github/workflows/report-failures.yaml`.

## Starting a run from a release

A producing project's release starts `aggregate.yaml` once its packages are attached, through the
dispatch inputs of the shared `release-attach` action, whose README describes them.  Without it,
a release waits for the hourly schedule, which GitHub runs late or skips under load.

- **The credential is the `publish-artefact` GitHub App.**  It must be installed only on
  the package repositories: this one, [L337-org/dnf](https://github.com/L337-org/dnf), which serves
  the RPM packages, and [L337-org/homebrew-tap](https://github.com/L337-org/homebrew-tap), which
  serves the Homebrew formulae.  It must have the single repository permission *Actions: read and
  write*.  Its ID and private key are the organisation secrets `PUBLISH_ARTEFACT_APP_ID` and
  `PUBLISH_ARTEFACT_PRIVATE_KEY`, which must be shared only with the repositories that start a
  workflow in any of them.  `release-attach`'s README says what token each release mints from
  them.
- **What a leaked key can do.**  Push, no.  It can start, cancel or disable this repository's
  workflows and delete their runs, so it can stop publishing.  It can also dispatch a workflow at
  any branch or tag, with any inputs it declares, and re-run a past run.  Three rules keep those
  from changing what is published:
  - The signing keys, `APT_GPG_PRIVATE_KEY` and `CI_COMMIT_SIGNING_KEY`, must be secrets of the
    `publish` environment, never of the repository, and that environment must allow only `main`.
    `aggregate.yaml`'s job declares it, and GitHub enforces the branch policy whatever another
    branch's copy of the workflow says.
  - No workflow that can be dispatched may declare inputs; `scripts/check-dispatch-inputs.py`
    fails the premerge checks if one does.  It sees only `main`'s workflows; one on another
    branch could declare inputs, and gets no keys because of the environment, which is the
    guard that holds for every ref.
  - **Accepted limitation:** a re-run replays its original commit, and GitHub allows one for 30
    days, so a leaked key can re-publish with any `main` of the last 30 days, built from the
    releases that exist at the time.  Rotating the key ends it.
  - **Accepted limitation:** one App starts every package repository, so a key leaked from a project
    that releases no `.deb` can do all this here too.  An App for each would keep them apart, at the
    cost of another key to hold and rotate, and with these rules a leak can still only stop
    publishing or repeat it.
- **Rotating the key**: in the App's settings, generate a new private key, replace the
  `PUBLISH_ARTEFACT_PRIVATE_KEY` secret's value with it, and delete the old key.
- **Setting up the `publish` environment**, which nothing in this repository can create or
  check:
  1. In the repository's settings, create the environment `publish`, and under *Deployment
     branches and tags* allow only the branch `main`.  An environment a workflow names that does
     not exist is created on first use with no branch policy at all.
  2. Add `APT_GPG_PRIVATE_KEY` and `CI_COMMIT_SIGNING_KEY` to it, each the base64 of the
     exported secret key, as `aggregate.yaml` decodes them.
  3. After a run has published from it, delete the repository-level copies: a repository
     secret stays readable from any ref.
  4. Verify: `gh api repos/L337-org/apt/environments/publish/deployment-branch-policies` lists
     only `main`; `gh api repos/L337-org/apt/environments/publish/secrets` lists both keys; and
     `gh api repos/L337-org/apt/actions/secrets` lists neither.
- **If a release's start fails**, its packages are already attached: press *Run workflow* here,
  or let the schedule pick it up.

## Onboarding a new project

1. Make the project's release workflow attach its `.deb` to the GitHub Release.  A release marked
   pre-release goes to `testing/`, and any other to the main repository.
2. Add one entry to `repos.yaml` here, once the project has published a `.deb`, either kind.
3. To have its releases start the aggregator, share the two `PUBLISH_ARTEFACT_*` organisation secrets
   with it and pass the dispatch inputs to `release-attach` in its release workflow.  Without
   that, its releases wait for the hourly schedule.
4. Its packages appear once a run has happened (or press *Run workflow*): full releases at
   `https://apt.l337.org/`, and pre-releases at `https://apt.l337.org/testing/`.

Users need only one sources entry for every L337-org full release, and a second, below, for
pre-releases:

    curl -fsSL https://apt.l337.org/l337-apt.gpg | sudo tee /usr/share/keyrings/l337-apt.gpg >/dev/null
    echo "deb [signed-by=/usr/share/keyrings/l337-apt.gpg] https://apt.l337.org/ ./" | sudo tee /etc/apt/sources.list.d/l337-apt.list
    sudo apt update

(`send-to-influx.gpg` is the same key under its historical name, kept so pre-existing installs
never need to re-fetch.)

## Testing pre-releases

To take pre-releases as well, add the testing repository beside the main one, after the setup
above:

    echo "deb [signed-by=/usr/share/keyrings/l337-apt.gpg] https://apt.l337.org/testing/ ./" | sudo tee /etc/apt/sources.list.d/l337-apt-testing.list
    sudo apt update

- **apt takes the highest version across both.**  A pre-release installs while it is the newest
  version, and the final release replaces it once published.  Pre-release versions sort below
  their final release, as in `8.0.0~rc1` before `8.0.0`.
- **Removing the line stops further pre-releases**, but does not downgrade one already installed:
  it stays until a newer version replaces it.
- **A project still at 0.x publishes only pre-releases**, so its packages are in `testing/` alone,
  and installing it needs only that line.
- **unattended-upgrades takes neither repository by default**, since its default patterns name
  only Debian's own.  The testing repository's `Release` carries `Suite: testing` and
  `Label: L337 testing`, which an `Origins-Pattern` or an apt pin can match; the main one carries
  neither.
- `testing/` keeps the newest few pre-releases of each project: `keep_last_n_testing` in
  `repos.yaml`, or the default in `scripts/sync-debs.py`.

## Keys

- APT package signing: `E46E42647810338BDA88730E97CF6528E790FC9E` (public halves published as
  `l337-apt.gpg` / `send-to-influx.gpg`, committed in `templates/`). **Must be the binary
  (dearmored) export** - `signed-by=` hands the file straight to `gpgv`, which cannot parse an
  ASCII-armored key and fails every install with `NO_PUBKEY`/"not signed". Re-export as
  `gpg --export <fingerprint> > templates/l337-apt.gpg` (no `--armor`), or pipe an armored export
  through `gpg --dearmor`, and copy the identical bytes to `templates/send-to-influx.gpg`.
- CI commit signing: `EA20403748B47716E87D56E37FECBE1F16617F8B` (public half registered to the
  maintainer's GitHub account; separate trust domain and rotation cycle from the APT key).
