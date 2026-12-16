# CI and the publishing workflows

Deep detail behind the summaries in [../AGENTS.md](../AGENTS.md). Read this before changing
anything under `.github/workflows/`.

### The `report-cancelled-as-failure` job (`aggregate.yaml`, `channel-install.yaml`)

One job per scheduled workflow, `needs` the real job, `if: always() && needs.<job>.result ==
'cancelled'`, and does nothing but emit an error annotation and `exit 1`. Its whole purpose is to
turn the `cancelled` conclusion a `timeout-minutes` kill produces into a `failure`, so an
unattended hang notifies and shows up in a failed-run sweep instead of passing unseen.

It is safe in these two workflows **because** both set `cancel-in-progress: false`: nothing cancels
a run in progress, so for a run that started, the routes to `cancelled` are the timeout and someone
pressing cancel, and both deserve a notification on a run nobody is watching.  A run still pending
when another is queued is replaced before it starts and loses nothing, since the next run pulls
every release, so any report of it as a failure is a false alarm.  The Slack reporter does post one
when a different trigger replaced it, such as a scheduled run replacing one a release started.
`premerge.yaml` deliberately has
**no** equivalent - `cancel-in-progress: true` there means a superseded re-push cancels routinely,
so the guard would fire on ordinary PR activity; a cancelled premerge run also blocks the merge in
front of a human, which is the notification. Adding it there would need the ruleset updating too,
since a new job name is not a required check.

### `.github/workflows/aggregate.yaml` - the publishing run

Runs on `workflow_dispatch`, which producing projects' releases send through the `publish-artefact`
App, hourly as a fallback (`cron: "17 * * * *"`), in the `publish` environment, whose secrets are
the signing keys and which only `main` may use, with `concurrency.group: aggregate`
(`cancel-in-progress: false`, so a slow run is waited out rather than aborted mid-publish; a run
queued behind it replaces any already pending, which loses nothing, since every run pulls every
release). Steps, in order:

1. Check out `main` (config + templates) and `gh-pages` (the published tree) side by side.
2. `scripts/sync-debs.py` fetches missing `.deb`s per `repos.yaml` and prunes ones outside the
   configured windows: full releases into the root, within `keep_last_n`, and pre-releases into
   `testing/`, within `keep_last_n_testing`.  The step creates `testing/` first, since the script
   requires both directories to exist.
3. Copy `templates/` over `gh-pages` verbatim.
4. `scripts/build-index.sh` regenerates `Packages`/`Packages.gz`/`Release`, once in the root and
   once in `testing/` with `--suite testing --label "L337 testing"` - **unconditionally,
   before change detection**, so a change to *how* the index is built reaches the published repo
   on the very next run rather than waiting for an unrelated `.deb` or template to change.
5. `scripts/detect-changes.sh . testing` decides whether anything is actually worth publishing,
   comparing each directory's index by the same rules; if not, the
   job stops here with no commit (hourly runs between releases are no-ops).
6. Only when something changed: import `APT_GPG_PRIVATE_KEY` into its own GnuPG homedir and sign
   both `Release` files -> `Release.gpg`/`InRelease`, since both are regenerated with a new `Date:` (the index was already generated in step 4 - re-generating
   here would re-stamp a new `Date:` after detection had already settled, defeating the point).
7. Import `CI_COMMIT_SIGNING_KEY` into a **second, separate** GnuPG homedir, then commit and push
   to `gh-pages` signed with it. The `gh-pages` branch ruleset requires verified commit signatures,
   and the two keys are kept in separate `GNUPGHOME`s so git's invocation of `gpg` for commit
   signing can only ever reach the commit-signing key, never the APT signing key - deliberate
   isolation between two independent trust domains (see "Keys" below), not just tidiness.

Both signing-secret imports fail loudly (`::error` + non-zero exit) if the secret is unset, rather
than silently skipping signing.

**A failed run files no issue, and that is a decision rather than an omission.** The org standard for
unattended runs is normally to raise a deduplicated issue, and it was considered here after four
consecutive hourly runs failed unnoticed during a GitHub incident. Rejected because an issue is only
worth as much as its visibility, and the maintainer does not routinely watch **this** repo's issues,
whereas GitHub's own workflow-failure notification does reach them - so filing one would be strictly
less visible than the alert that already exists, while adding `issues: write` to a workflow that
holds both signing keys. The louder channel is Slack: `report-failures.yaml` posts a failed
run, below, from a separate workflow that holds neither key.

### `.github/workflows/premerge.yaml` - the PR gate

Before this workflow existed, `aggregate.yaml` ran only on schedule/dispatch, so a pull request
(a Dependabot action bump, in particular) carried no status checks at all - a bump that broke
publishing would only surface on the next hourly run against the real `gh-pages`. Six jobs, all
required status checks on `main`'s ruleset:

- **`action-pins`**: runs the shared action-pins check from `L337-org/github-workflows`, at the
  major-version tag in the step's `uses:`, over its default directories, which are the ones this
  repository's own inline copy used to search. What it accepts is described in that repository's
  README rather than here, where it would drift. The aggregate workflow imports both signing
  keys, so a mutable tag/branch ref on a third-party action is a real supply-chain risk here, not
  a style nit; Dependabot bumps the SHA (rewriting the trailing `# vX.Y.Z` comment) so pinning
  doesn't mean going stale. `L337-org/github-workflows` itself is referenced at its major-version
  tag, everywhere but `aggregate.yaml` (below).
- **`repo-hygiene`**: runs the shared hygiene check from `L337-org/github-workflows`, at the
  major-version tag in the step's `uses:`, so every repository in the organisation runs one copy
  of the conventions they share rather than each carrying its own. What it checks, and how to run
  it locally at that version, is in that repository's README. One of those conventions, every CI
  job declaring a usable timeout, has history specific to this repository. The timeout half used
  to live inside `action-pins` here; keeping both would be two guards checking one thing and
  drifting the first time either was edited, which is the divergence a single shared copy exists
  to avoid. Without a timeout a job inherits GitHub's **6-hour**
  default. That is not theoretical: a hang in `Install apt repo tooling` stalled the hourly
  publisher for six hours and, because `cancel-in-progress: false` keeps one pending run per
  group, silently **cancelled every run queued behind it** while reporting nothing, since a stall
  is not a failure. Four jobs run `apt-get install` on the runner, which is where that hang
  happened, through `scripts/install-tools.sh`. That reads only Ubuntu's package lists, because the
  runner also lists Microsoft's server, and `apt-get update` fails if any server listed refuses it.
  Every job is set to **15 minutes** against a normal runtime under 40 seconds: enough
  headroom that it cannot fire on a slow-but-working run. Be careful about what that buys you: a
  job killed by `timeout-minutes` reports `conclusion: **cancelled**`, never `failure` and never
  `timed_out`, so **the timeout alone raises no workflow-failure notification** and is invisible to
  any tooling sweeping for failed runs. This was confirmed the hard way - the same hang recurred
  five times in ~16.5 hours in Aug 2026 and every occurrence had to be found by reading the run
  list by hand. Converting the cancellation into a failure is a separate job,
  `report-cancelled-as-failure`, described near the top of this document, and it exists only in the
  two scheduled workflows. The check lives in this job
  rather than a new one because the job name is a required check on `main` and a new one would need
  adding to the ruleset - which is also why the name still mentions only pins.
- **`change-detection`**: runs `scripts/test-detect-changes.sh` against synthetic fixtures.
- **`sync-guard`**: runs `scripts/test-sync-debs.sh` against a stubbed `gh`. Covers what
  `aggregate-dry-run` structurally cannot: a dry run cannot choose which repo comes back empty, or
  what each release's pre-release flag is, so it cannot exercise the prune guard or the split.
- **`index-guard`**: runs `scripts/test-build-index.sh`, which drives `build-index.sh` against a
  *deliberately broken* `apt-ftparchive` stub. Deliberately separate from `aggregate-dry-run`:
  that job proves the guard **accepts** a real index, this one proves it still **rejects** a bad
  one. A guard that has quietly stopped firing is indistinguishable from a passing guard in the
  dry run, which is the gap this closes. Needs no `dpkg`/`apt-utils` - the suite stubs both.
- **`aggregate-dry-run`**: runs the *same* `sync-debs.py` and `build-index.sh` the publishing run
  uses, into a scratch directory, then asserts the generated `Packages` has at least one record
  (guards against the index "succeeding" empty and publishing a repo that resolves for clients but
  offers nothing), and that each index lists only `.deb` files directly in its own directory, which
  is the one check of the top-level scan against the real `dpkg-scanpackages` (the suite stubs
  it). `build-index.sh`'s own `Release` guard (see below) fails this job too, without
  needing a step here, because it's inside the script both workflows call.

The dry run deliberately stops short of signing and pushing: it calls the same `scripts/` the
publishing run calls (so it can't drift from what actually ships), but is **never given the signing
secrets**, so it cannot touch `gh-pages` even by mistake - the job's `permissions: contents: read`
at the workflow level backs that up structurally, not just by omission of secrets.

### `.github/workflows/code-review.yaml` - the Claude review

Calls the shared review workflow in `L337-org/github-workflows`, at its major-version tag. What
it does is in that repository's README and is not restated here, because it changes there. When
and for whom this repository asks for a review is in the header of `code-review.yaml`.

**The review is advisory.** It is not a required check and does not approve the pull request,
which is a deliberate exception to the premerge jobs all being required status checks. The calling
job has no `timeout-minutes` because GitHub forbids one on a reusable-workflow call; the shared
workflow's own jobs carry the bound, and the hygiene check reports that call as not checked.

### `.github/workflows/channel-install.yaml` - does the published channel actually install?

Daily (`cron: "17 5 * * *"`, offset from the daily external channel check) and on
`workflow_dispatch`. Runs the **documented** sources setup inside a
`debian:stable-slim` container and installs every package the main repository advertises, then
adds the documented testing source line and does the same for every package `testing/`
advertises, which may be none. No secrets,
`permissions: contents: read` - it only reads a public channel.

It exists because everything else that watches the channel *inspects* it: the daily external
check verifies versions, sizes, hashes and both signatures without ever running an apt client,
and `aggregate-dry-run` builds an index in a scratch directory without ever installing from the
published one. The `apt-get update` line is the real test - apt verifies `InRelease` against the
keyring and checks `Packages` against the hashes in `Release`, so a bad signature or wrong hash
fails there rather than being reasoned about. The final check is that the **installed** version
equals the **advertised** candidate, which is what catches a channel serving something other
than what its index claims.

Every install is a `--reinstall`.  Once a final release is out it is newer than the pre-releases
`testing/` still holds, so the second pass finds the package already installed from the first.  Without
the option apt then downloads nothing, and the check fails over a repository that is fine.

Three deliberate decisions, recorded so they are not re-litigated:

- **It lives here, not in each producing project.** The channel is what is under test and this
  repo is its single writer; a copy per producer would duplicate tests of infrastructure those
  repos do not control.
- **Upgrade testing is deliberately NOT here.** Upgrading from the previous release exercises a
  package's own maintainer scripts, which belong with the code that produces them.
- **No issue is filed on failure.** GitHub's own workflow-failure notification and the Slack
  post from `report-failures.yaml` are the alerts.  Considered and rejected as unnecessary, not
  overlooked.

Two known limitations: the setup commands duplicate the two lines in `README.md` and can drift
from them; and the package lists are fetched from the published indexes over HTTPS rather than
read back out of apt's own lists, so they cover future producers automatically, in either
repository, but say nothing about a producer whose packages never reached an index at all.

Both fetches from the channel, the signing key and the index, go through one helper that uses
curl's own retry (`--retry 2 --retry-connrefused`). Do not change it to `--retry-all-errors`: that
retries a 404, and a missing index must fail at once rather than a minute later. A resolver
failure is consequently not retried, which is accepted. Keep `-S --no-progress-meter` rather than
`-s`, or the per-attempt retry warnings vanish. Retry the transport only - every check after a
successful fetch is about what the channel served.

Failure to reach the channel, an HTTP error from it, and an index that parses to no packages are
three separate messages. They were once one, so a run that could not connect reported the channel
as advertising no packages.

### `.github/workflows/report-failures.yaml` - failed runs reach Slack

A watcher for the shared Slack reporter in `L337-org/github-workflows`, at its major-version
tag.
`workflow_run` starts it when a workflow in its `workflows:` list completes, and it asks the
reporter for runs started by:

- a schedule, a push or a release;
- a pull request, since a failing run's page is easy to miss;
- a dispatch, since that is how a producing project's release starts the aggregator, and GitHub
  notifies only the App that started it, which is nobody.  A run started by hand is a dispatch too,
  so its failure is posted although somebody is watching.

A review asked for by comment is left out on purpose: whoever asked is watching.  What is posted for
each, and what happens when a post fails, is in that repository's README; it is not restated here
because it would drift.

- **Adding a workflow.**  Give it a `name:` and add that name to `workflows:`, exactly as
  written, since GitHub matches on it.  The shared hygiene check enforces the list, so a rename
  that leaves it behind fails `repo-hygiene`.
- **Where it posts.**  To the channel named in its `channel:`, through the bot token in
  `SLACK_BOT_TOKEN`.
- **It holds no signing key** and needs only `actions: read` and `contents: read`, which is
  why the post is a separate workflow rather than a step in `aggregate.yaml`.
- GitHub reads `workflow_run` only from the default branch, so a change here is tested only once
  merged.

### `.github/workflows/announce-pull-requests.yaml` - pull requests reach Slack

Calls the shared announcer, which the github-workflows README describes.  `SLACK_BOT_TOKEN` must
also be a Dependabot secret, or Dependabot's pull requests are not announced.

### `aggregate.yaml` takes only commit SHAs

**Every `uses:` in `aggregate.yaml` is a 40-hex commit SHA or a local `./` path, and none is from
`L337-org/github-workflows`,** because it holds both signing keys and a moved tag must not reach
them.  `scripts/check-aggregate-pins.sh` enforces this in the `action-pins` job.

### No workflow that can be dispatched takes inputs

**No `workflow_dispatch` trigger here declares inputs,** because the `publish-artefact` App's token,
held by producing projects, has `actions: write` here, which can dispatch any workflow with any
inputs it declares.  `scripts/check-dispatch-inputs.py` enforces this in the `action-pins` job,
reading each workflow with PyYAML.  It is one of the rules the README's *What a leaked key can do*
depends on; the other is the `publish` environment, which GitHub holds, not this repository.
