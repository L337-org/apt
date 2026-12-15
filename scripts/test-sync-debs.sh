#!/usr/bin/env bash

# Tests scripts/sync-debs.py's refusal rules against a stubbed GitHub API.
#
# The case that matters most is the multi-repo one. The prune guard used to be global, which is
# indistinguishable from a per-repo guard while exactly one repo is configured, and silently
# stops being safe when a second is added: one repo returning nothing while another is healthy
# would have pruned the first project's packages and pushed that as a normal publish. That
# cannot be caught by inspection of a single-repo config, so it is pinned here.
#
# `gh` is stubbed on PATH and download URLs are file:// URLs, so the suite needs no network and
# no credentials - only python3 with PyYAML, which the workflows already install.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SYNC="$SCRIPT_DIR/sync-debs.py"
failures=0

tmpdir=${TMPDIR:-/tmp}
tmpdir=${tmpdir%/}
TMP_ROOT=$(mktemp -d "$tmpdir/sync-debs-tests.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

STUBS="$TMP_ROOT/stubs"
mkdir -p "$STUBS"

# The stub answers `gh api repos/<owner>/<name>/releases?...` from a fixture file named after
# the repo, so each case decides per repo what the API appears to return. A fixture holding the
# word FAIL makes the stub exit non-zero with a message on stderr, standing in for an API error.
cat > "$STUBS/gh" <<'STUB'
#!/usr/bin/env bash
# Invoked as: gh api --paginate --slurp repos/<owner>/<name>/releases?per_page=100
for arg in "$@"; do
    case $arg in repos/*) path=$arg ;; esac
done
if [ "$*" != "api --paginate --slurp $path" ]; then
    echo "stub gh: unexpected arguments: $*" >&2
    exit 5
fi
repo=${path#repos/}
repo=${repo%%/releases*}
fixture="$FIXTURES/${repo//\//_}.json"
if [ ! -f "$fixture" ]; then
    echo "stub gh: no fixture for $repo" >&2
    exit 4
fi
if grep -q FAIL "$fixture"; then
    echo "HTTP 503: upstream is having a bad day (fixture-driven failure)" >&2
    exit 1
fi
# A fixture holds one page of releases, or several pages already wrapped as --slurp gives them,
# marked by a first line reading PAGES.
if [ "$(head -1 "$fixture")" = PAGES ]; then
    tail -n +2 "$fixture"
else
    printf '['; cat "$fixture"; printf ']'
fi
STUB
chmod +x "$STUBS/gh"

# A release carrying one .deb, whose download URL is a local file so sync() can fetch it. A
# fourth argument of true marks it pre-release.
release_object() {
    local name=$1 version=$2 payload=$3 prerelease=${4:-false}
    printf '{"prerelease":%s,"assets":[{"name":"%s_%s_all.deb","browser_download_url":"file://%s"}]}' \
        "$prerelease" "$name" "$version" "$payload"
}

release_with_deb() {
    printf '[%s]' "$(release_object "$@")"
}

new_case() {
    local dir
    dir=$(mktemp -d "$TMP_ROOT/case.XXXXXX")
    mkdir -p "$dir/fixtures" "$dir/dest" "$dir/testing"
    printf 'a real deb would be here\n' > "$dir/payload.deb"
    echo "$dir"
}

# Run sync-debs.py against a case directory, keeping output and status for the assertions.
run_sync() {
    local dir=$1
    set +e
    FIXTURES="$dir/fixtures" PATH="$STUBS:$PATH" \
        python3 "$SYNC" --repos-config "$dir/repos.yaml" --dest "$dir/dest" \
        --testing-dest "$dir/testing" --allow-file-urls > "$dir/out" 2>&1
    RUN_STATUS=$?
    set -e
    OUT="$dir/out"
}

expect_status() {
    local name=$1 expected=$2
    if [ "$RUN_STATUS" = "$expected" ]; then
        printf 'ok    %-44s exit=%s\n' "$name" "$RUN_STATUS"
    else
        printf 'FAIL  %-44s expected exit=%s, got exit=%s\n' "$name" "$expected" "$RUN_STATUS"
        sed 's/^/        /' "$OUT"
        failures=$((failures + 1))
    fi
}

expect_output() {
    local name=$1 pattern=$2
    if grep -qE -- "$pattern" "$OUT"; then
        echo "ok      $name"
    else
        printf 'FAIL    %s (no match for /%s/ in)\n' "$name" "$pattern"
        sed 's/^/        /' "$OUT"
        failures=$((failures + 1))
    fi
}

expect_true() {
    local name=$1 condition=$2
    if [ "$condition" = true ]; then
        echo "ok      $name"
    else
        echo "FAIL    $name"
        failures=$((failures + 1))
    fi
}

# 1. Two repos, one empty and one healthy. Must refuse, and must not delete anything - this is
#    the case a global guard gets wrong, because the healthy repo keeps `wanted` non-empty.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
printf '[]' > "$d/fixtures/org_beta.json"
: > "$d/dest/beta_9.9_all.deb"
: > "$d/dest/alpha_0.1_all.deb"
run_sync "$d"
expect_status "one repo empty, one healthy" 1
expect_output "  refusal names the empty repo" 'no \.deb assets selected from org/beta'
expect_output "  refusal says what it is protecting" 'main directory holds 2 \.deb file\(s\) and the testing directory 0'
[ -f "$d/dest/beta_9.9_all.deb" ] && [ -f "$d/dest/alpha_0.1_all.deb" ] && ok=true || ok=false
expect_true "  nothing was pruned" "$ok"

# 2. Every repo empty - the case that actually occurred. Must still refuse.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
printf '[]' > "$d/fixtures/org_alpha.json"
printf '[]' > "$d/fixtures/org_beta.json"
: > "$d/dest/alpha_0.1_all.deb"
run_sync "$d"
expect_status "every repo empty" 1
expect_output "  refusal names both repos" 'org/alpha, org/beta'
[ -f "$d/dest/alpha_0.1_all.deb" ] && ok=true || ok=false
expect_true "  nothing was pruned" "$ok"

# 3. Releases exist but none carries a .deb - a broken release workflow upstream, not an outage.
#    The counts must distinguish it from an empty API response.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
printf '[{"assets":[{"name":"notes.txt","browser_download_url":"file:///dev/null"}]},{"assets":[]}]' \
    > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "releases exist, none with a .deb" 1
expect_output "  counts distinguish this from an empty API reply" 'returned 2 release\(s\); with \.deb assets, 0 full release\(s\) selected for main and 0 pre-release\(s\) for testing'

# 4. An empty API reply says so, with a release count of zero.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
printf '[]' > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "API returned no releases at all" 1
expect_output "  counts show zero releases, not just zero selected" 'returned 0 release\(s\); with \.deb assets, 0 full'

# 5. repos.yaml listing no repos is a config mistake here, and must read differently again. An
#    empty list and a missing key are reported separately: one is "you removed the last entry",
#    the other is "this file is not shaped the way it should be".
d=$(new_case)
printf 'repos: []\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repos.yaml lists no repos" 1
expect_output "  message blames the config, not the API" 'repos: is empty, so nothing can be selected'

d=$(new_case)
printf 'keep_last_n: 5\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repos.yaml has no repos: key" 1
expect_output "  message says the key is missing, not that the list is empty" 'has no repos: key'
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

# repos: null is a different mistake from an absent key, and needs a different message - the same
# distinction made at entry level for repo: false. Saying a key is missing when it is plainly
# there sends the reader looking for something that is not the problem.
d=$(new_case)
printf 'repos: null\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repos: is present but null" 1
expect_output "  described as present but empty" 'repos: is present but empty'
grep -q 'has no repos: key' "$OUT" && ok=false || ok=true
expect_true "  not misreported as a missing key" "$ok"

# 5b. A malformed repos.yaml must be reported against the file, not raised as a traceback naming
#     a Python type. An empty file parses as None, a top-level list parses as a list, and an
#     entry without a repo key raises KeyError - three tracebacks for one kind of hand-editing
#     mistake, in the one file a human is expected to edit.
d=$(new_case)
: > "$d/repos.yaml"
run_sync "$d"
expect_status "repos.yaml is empty" 1
expect_output "  message names the file, not a Python type" 'repos\.yaml is empty'
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

d=$(new_case)
printf -- '- just\n- a list\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repos.yaml top level is a list" 1
expect_output "  message says what the top level should be" 'must contain a mapping with a repos: key'
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

d=$(new_case)
printf 'repos:\n  - keep_last_n: 5\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repos entry has no repo key" 1
expect_output "  message names the offending entry position" 'entry 1 under repos: has no repo key'
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

# 5a. Invalid YAML is the likeliest hand-editing mistake of all - an indentation slip or a stray
#     bracket - and it reaches the parser before any shape check can run, so it needs its own
#     handling or the whole validation effort regresses to a stack trace at the first typo.
d=$(new_case)
printf 'repos: [unclosed\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repos.yaml is not valid YAML" 1
expect_output "  message names the file as the problem" 'is not valid YAML'
expect_output "  PyYAML's line and column are quoted, not summarised" 'line [0-9]+, column [0-9]+'
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

# 5a2. An unreadable or absent config file is the same class: the path is known, so say so.
d=$(new_case)
run_sync_missing() {
    set +e
    FIXTURES="$1/fixtures" PATH="$STUBS:$PATH" \
        python3 "$SYNC" --repos-config "$1/does-not-exist.yaml" --dest "$1/dest" \
        --testing-dest "$1/testing" > "$1/out" 2>&1
    RUN_STATUS=$?
    set -e
    OUT="$1/out"
}
run_sync_missing "$d"
expect_status "repos.yaml does not exist" 1
expect_output "  message names the file and why it could not be read" 'cannot read .*does-not-exist\.yaml'
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

# 5b2. A malformed repo value must be reported as a config mistake, not as an API 404. It never
#      crashed - it reached gh and returned "Not Found" - but that sends the reader to GitHub to
#      look for a deleted repo instead of to this file to fix a typo.
d=$(new_case)
printf 'repos:\n  - repo: 123\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repo is not a string" 1
expect_output "  reported against the file, not as a 404" 'has repo=123 - it must be a single owner/name'
# Deliberately matches only gh's own failure line, not the string "404" - the refusal message
# itself mentions 404, so a looser pattern matches the very output it is meant to rule out.
grep -q 'gh api failed' "$OUT" && ok=false || ok=true
expect_true "  gh was never called" "$ok"

# A present-but-falsy repo must not be reported as a missing key: the key is there with a wrong
# value, and a truthiness test both misdescribes it and skips the shape check that would say so.
d=$(new_case)
printf 'repos:\n  - repo: false\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repo is present but false" 1
expect_output "  described as a bad value, not a missing key" 'has repo=False'
grep -q 'has no repo key' "$OUT" && ok=false || ok=true
expect_true "  not misreported as a missing key" "$ok"

d=$(new_case)
printf 'repos:\n  - repo: null\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repo is present but null" 1
expect_output "  described as a bad value" 'has repo=None'

d=$(new_case)
printf 'repos:\n  - just a string\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "entry is not a mapping" 1
expect_output "  says the entry is not a mapping" 'is not a mapping'

d=$(new_case)
printf 'repos:\n  - keep_last_n: 3\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "entry omits repo entirely" 1
expect_output "  and this one really is a missing key" 'has no repo key'

d=$(new_case)
printf 'repos:\n  - repo: owner/name/extra\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repo has too many slashes" 1
expect_output "  names the offending value" "repo='owner/name/extra'"

d=$(new_case)
printf 'repos:\n  - repo: owner /name\n' > "$d/repos.yaml"
run_sync "$d"
expect_status "repo contains whitespace" 1
expect_output "  whitespace is rejected too" "repo='owner /name'"

# 5c. keep_last_n is hand-edited too, so its shape gets the same treatment. A non-integer used to
#     reach int() and raise ValueError, and anything below 1 was accepted while behaving as 1,
#     because the selection loop breaks on `with_debs >= keep` after adding a release.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n: five\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "keep_last_n is not a number" 1
expect_output "  message names the entry and the value" "keep_last_n='five'"
grep -q Traceback "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n: 0\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "keep_last_n is zero" 1
expect_output "  rejected rather than silently treated as one" 'must be a whole number of releases, 1 or more'

d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n: true\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "keep_last_n is a boolean" 1
expect_output "  a bool is not a count, despite isinstance(True, int)" 'keep_last_n=True'

# 5d. And the positive case: keep_last_n must actually limit the selection. Nothing tested that
#     the window works at all, only what happens when it is malformed.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n: 2\n' > "$d/repos.yaml"
python3 - "$d" <<'PY' > "$d/fixtures/org_alpha.json"
import sys
d = sys.argv[1]
url = f"file://{d}/payload.deb"
print("[" + ",".join(
    '{"assets":[{"name":"alpha_%s_all.deb","browser_download_url":"%s"}]}' % (v, url)
    for v in ("3.0", "2.0", "1.0")
) + "]")
PY
run_sync "$d"
expect_status "keep_last_n limits the window" 0
expect_output "  only the newest two of three were selected" 'returned 3 release\(s\); with \.deb assets, 2 full'
[ -s "$d/dest/alpha_3.0_all.deb" ] && [ -s "$d/dest/alpha_2.0_all.deb" ] && ok=true || ok=false
expect_true "  the newest two were fetched" "$ok"
[ -e "$d/dest/alpha_1.0_all.deb" ] && ok=false || ok=true
expect_true "  the third was left outside the window" "$ok"

# 5e. Two repos publishing the same .deb filename must refuse, naming both. The destination is a
#     flat directory, so it can serve only one file of that name: the previous behaviour let the
#     later repo win silently, publishing one project's package under a name another project also
#     claimed, decided by the order of repos.yaml and by what was already on disk. A run that
#     succeeds while serving the wrong project's package is worse than one that fails.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
printf 'from ALPHA\n' > "$d/alpha-payload.deb"
printf 'from BETA\n' > "$d/beta-payload.deb"
release_with_deb common 1.0 "$d/alpha-payload.deb" > "$d/fixtures/org_alpha.json"
release_with_deb common 1.0 "$d/beta-payload.deb" > "$d/fixtures/org_beta.json"
run_sync "$d"
expect_status "two repos claim the same .deb filename" 1
expect_output "  refusal names both repos" 'published by both org/alpha and org/beta - the main directory'
expect_output "  refusal names the file" 'common_1\.0_all\.deb is published by both'
[ -e "$d/dest/common_1.0_all.deb" ] && ok=false || ok=true
expect_true "  nothing was published under the contested name" "$ok"

# 6. gh exiting non-zero must name the repo and quote gh's own message, not raise a traceback.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
printf 'FAIL\n' > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "gh api exits non-zero" 1
expect_output "  error names the repo" 'gh api failed for org/alpha'
expect_output "  error quotes gh stderr verbatim" 'upstream is having a bad day'
grep -q 'Traceback' "$OUT" && ok=false || ok=true
expect_true "  no traceback" "$ok"

# 7. All repos healthy: the happy path still fetches what is missing and prunes what is not
#    wanted, so the guard has not been turned into a blanket refusal.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
release_with_deb beta 2.0 "$d/payload.deb" > "$d/fixtures/org_beta.json"
: > "$d/dest/stale_0.1_all.deb"
run_sync "$d"
expect_status "all repos healthy" 0
[ -s "$d/dest/alpha_1.0_all.deb" ] && [ -s "$d/dest/beta_2.0_all.deb" ] && ok=true || ok=false
expect_true "  both wanted .debs fetched" "$ok"
[ -f "$d/dest/stale_0.1_all.deb" ] && ok=false || ok=true
expect_true "  the unwanted .deb was pruned" "$ok"

# 8. Pre-releases go to the testing directory and full releases to the main one, each pruned on
#    its own: neither directory may receive or keep the other's packages.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
printf '[%s,%s]' \
    "$(release_object alpha '2.0~rc1' "$d/payload.deb" true)" \
    "$(release_object alpha 1.0 "$d/payload.deb")" > "$d/fixtures/org_alpha.json"
: > "$d/dest/alpha_0.9~rc1_all.deb"
: > "$d/testing/alpha_0.9_all.deb"
run_sync "$d"
expect_status "pre-releases and full releases split" 0
expect_output "  counts each kind" '1 full release\(s\) selected for main and 1 pre-release\(s\) for testing'
[ -s "$d/dest/alpha_1.0_all.deb" ] && [ ! -e "$d/dest/alpha_2.0~rc1_all.deb" ] && ok=true || ok=false
expect_true "  main holds the full release only" "$ok"
[ -s "$d/testing/alpha_2.0~rc1_all.deb" ] && [ ! -e "$d/testing/alpha_1.0_all.deb" ] && ok=true || ok=false
expect_true "  testing holds the pre-release only" "$ok"
[ ! -e "$d/dest/alpha_0.9~rc1_all.deb" ] && [ ! -e "$d/testing/alpha_0.9_all.deb" ] && ok=true || ok=false
expect_true "  each directory pruned what it should not hold" "$ok"

# 9. Each directory has its own window: keep_last_n_testing defaults to 3, and a run of
#    pre-releases newer than every full release does not push the full releases out of main.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n: 2\n' > "$d/repos.yaml"
python3 - "$d" <<'PY' > "$d/fixtures/org_alpha.json"
import json, sys
url = f"file://{sys.argv[1]}/payload.deb"
releases = [("3.0~rc%d" % n, True) for n in (5, 4, 3, 2, 1)] + [("2.0", False), ("1.0", False), ("0.9", False)]
print(json.dumps([
    {"prerelease": pre, "assets": [{"name": f"alpha_{v}_all.deb", "browser_download_url": url}]}
    for v, pre in releases
]))
PY
run_sync "$d"
expect_status "separate windows" 0
expect_output "  two full releases and the default three pre-releases" '2 full release\(s\) selected for main and 3 pre-release\(s\) for testing'
(cd "$d/testing" && printf "%s\n" *) | LC_ALL=C sort | tr '\n' ' ' > "$d/got"
[ "$(cat "$d/got")" = "alpha_3.0~rc3_all.deb alpha_3.0~rc4_all.deb alpha_3.0~rc5_all.deb " ] && ok=true || ok=false
expect_true "  testing holds the newest three pre-releases" "$ok"
(cd "$d/dest" && printf "%s\n" *) | LC_ALL=C sort | tr '\n' ' ' > "$d/got"
[ "$(cat "$d/got")" = "alpha_1.0_all.deb alpha_2.0_all.deb " ] && ok=true || ok=false
expect_true "  main holds the newest two full releases" "$ok"

# 10. keep_last_n_testing set explicitly, and validated like keep_last_n.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n_testing: 1\n' > "$d/repos.yaml"
printf '[%s,%s]' \
    "$(release_object alpha '1.0~rc2' "$d/payload.deb" true)" \
    "$(release_object alpha '1.0~rc1' "$d/payload.deb" true)" > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "keep_last_n_testing limits the testing window" 0
[ -s "$d/testing/alpha_1.0~rc2_all.deb" ] && [ ! -e "$d/testing/alpha_1.0~rc1_all.deb" ] && ok=true || ok=false
expect_true "  only the newest pre-release was kept" "$ok"

d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n    keep_last_n_testing: 0\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "keep_last_n_testing is zero" 1
expect_output "  rejected naming the key" 'keep_last_n_testing=0 - it must be a whole number of releases, 1 or more'

# 11. A repo with only pre-releases - a project still at 0.x - or only full releases is not
#     empty, and must not trip the guard. Counting each directory on its own would refuse every
#     run once such a repo was listed.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
release_with_deb alpha 0.1.0 "$d/payload.deb" true > "$d/fixtures/org_alpha.json"
release_with_deb beta 1.0 "$d/payload.deb" > "$d/fixtures/org_beta.json"
run_sync "$d"
expect_status "one repo only pre-releases, one only full" 0
[ -s "$d/testing/alpha_0.1.0_all.deb" ] && [ -s "$d/dest/beta_1.0_all.deb" ] && ok=true || ok=false
expect_true "  each landed in its directory" "$ok"

# 12. An empty repo still refuses with packages in the testing directory, and prunes neither.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
release_with_deb alpha 0.2.0 "$d/payload.deb" true > "$d/fixtures/org_alpha.json"
printf '[]' > "$d/fixtures/org_beta.json"
: > "$d/testing/beta_0.1~rc1_all.deb"
: > "$d/dest/beta_0.9_all.deb"
run_sync "$d"
expect_status "empty repo beside a testing-only repo" 1
expect_output "  refusal names the empty repo" 'no \.deb assets selected from org/beta'
expect_output "  refusal counts both directories" 'main directory holds 1 \.deb file\(s\) and the testing directory 1'
[ -f "$d/testing/beta_0.1~rc1_all.deb" ] && [ -f "$d/dest/beta_0.9_all.deb" ] && ok=true || ok=false
expect_true "  nothing was pruned in either directory" "$ok"

# 13. The same filename in both directories is two files, not a collision: each directory is
#     flat on its own. Two repos claiming one name in the testing directory still refuse.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
release_with_deb common 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
release_with_deb common 1.0 "$d/payload.deb" true > "$d/fixtures/org_beta.json"
run_sync "$d"
expect_status "same name, different directories" 0
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n  - repo: org/beta\n' > "$d/repos.yaml"
release_with_deb common 1.0 "$d/payload.deb" true > "$d/fixtures/org_alpha.json"
release_with_deb common 1.0 "$d/payload.deb" true > "$d/fixtures/org_beta.json"
run_sync "$d"
expect_status "two repos claim one name in testing" 1
expect_output "  refusal names the testing directory" 'published by both org/alpha and org/beta - the testing directory'

# 13b. Releases beyond the first page count. More than a page of pre-releases since the last full
#      release must not leave the main window empty, which the guard would not catch, because
#      the testing window keeps the repo from counting as empty.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
python3 - "$d" <<'PY' > "$d/fixtures/org_alpha.json"
import json, sys
url = f"file://{sys.argv[1]}/payload.deb"
def release(version, pre):
    return {"prerelease": pre, "assets": [{"name": f"alpha_{version}_all.deb", "browser_download_url": url}]}
first = [release(f"2.0~rc{n}", True) for n in range(100, 0, -1)]
second = [release("1.0", False)]
print("PAGES")
print(json.dumps([first, second]))
PY
: > "$d/dest/alpha_1.0_all.deb"
run_sync "$d"
expect_status "a full release on the second page" 0
expect_output "  counted from every page" 'returned 101 release\(s\); with \.deb assets, 1 full release\(s\) selected for main and 3'
[ -f "$d/dest/alpha_1.0_all.deb" ] && ok=true || ok=false
expect_true "  the full release was not pruned" "$ok"

# 13c. A reply that is not a list of pages is refused, not read as releases.
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
printf 'PAGES\n{"message":"odd"}\n' > "$d/fixtures/org_alpha.json"
run_sync "$d"
expect_status "releases in an unexpected shape" 1
expect_output "  says so, naming the repo" "org/alpha's releases in an unexpected shape"

# 14. The testing directory must be named, must exist, and must not be the main directory:
#     pruning deletes from it, and one directory for both would have each sync prune the other.
run_dirs() {
    local dir=$1 testing=$2
    set +e
    FIXTURES="$dir/fixtures" PATH="$STUBS:$PATH" \
        python3 "$SYNC" --repos-config "$dir/repos.yaml" --dest "$dir/dest" \
        --testing-dest "$testing" --allow-file-urls > "$dir/out" 2>&1
    RUN_STATUS=$?
    set -e
    OUT="$dir/out"
}
d=$(new_case)
printf 'repos:\n  - repo: org/alpha\n' > "$d/repos.yaml"
release_with_deb alpha 1.0 "$d/payload.deb" > "$d/fixtures/org_alpha.json"
: > "$d/dest/alpha_1.0_all.deb"
run_dirs "$d" "$d/missing"
expect_status "testing directory does not exist" 1
expect_output "  says which flag" '--testing-dest is not a directory'
run_dirs "$d" "$d/dest/"
expect_status "testing directory is the main directory" 1
expect_output "  refuses naming it" '--dest and --testing-dest are the same directory'
[ -f "$d/dest/alpha_1.0_all.deb" ] && ok=true || ok=false
expect_true "  nothing was pruned" "$ok"

echo
if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed."
    exit 1
fi
echo "All sync-debs checks passed."
