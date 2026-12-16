#!/usr/bin/env bash

# Regenerate the flat APT repo index in the current working directory, from the .deb files
# directly in it.
#
# Usage: build-index.sh [--suite SUITE --label LABEL]
#
# The served tree holds two flat repositories: the main one at its root, and the testing one in
# testing/. Run this once in each. Suite and Label go into Release, so apt and unattended-upgrades
# can tell the testing repository from the main one. The main one carries neither and must keep
# it that way: apt refuses `apt update` on a repository whose Release changes its Label or Suite
# until the user accepts the change by hand, so adding them would break every existing install.
#
# Signing is deliberately NOT done here. The publishing run calls this and then signs
# Release with the APT key; the pull-request dry run calls this alone, so it exercises
# the real index generation without needing - or having - access to any key.

set -euo pipefail

suite=
label=
while [ $# -gt 0 ]; do
    case $1 in
        --suite) suite=${2:?--suite needs a value}; shift 2 ;;
        --label) label=${2:?--label needs a value}; shift 2 ;;
        *) echo "::error::build-index.sh: unknown argument '$1'; expected --suite SUITE --label LABEL" >&2; exit 2 ;;
    esac
done
if { [ -n "$suite" ] && [ -z "$label" ]; } || { [ -z "$suite" ] && [ -n "$label" ]; }; then
    echo "::error::build-index.sh: --suite and --label go together, so that the testing repository is never told apart by one alone" >&2
    exit 2
fi

tmpdir=${TMPDIR:-/tmp}
tmpdir=${tmpdir%/}
work=$(mktemp -d "$tmpdir/build-index.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Both generators walk the whole tree below the directory they are given, so run here at the
# root they would index testing/ as well: its packages would reach every user of the main
# repository, and the main Release would carry testing/Release, whose Date: changes on every
# run, so every run would publish. Each therefore runs in a scratch directory holding only what
# belongs to this repository: symbolic links to the .deb files here, which dpkg-scanpackages
# follows, and copies of the two index files. Filename: stays ./<name>.deb, as served.
debs="$work/debs"
mkdir "$debs"
for deb in ./*.deb; do
    [ -e "$deb" ] || continue  # no .deb at all: the glob is left as written
    ln -s "$PWD/${deb#./}" "$debs/"
done

# --multiversion: without it dpkg-scanpackages emits only the newest version of each
# package, so repos.yaml's keep_last_n would store several .deb files while the index
# advertised just one - leaving the rest present on disk but uninstallable.
# An empty repository gives an empty Packages, which apt reads as offering nothing: right for a
# testing repository with no pre-releases in it.
#
# The entries are then sorted by package, version and filename.  dpkg-scanpackages sorts by
# package and version only, and leaves entries that tie, as one version built for two
# architectures does, in the order the filesystem lists the files, which can differ from one
# runner to the next.  Packages would then change with no package changing, and so would its
# hash in Release, which detect-changes.sh takes as a reason to publish.  Comparing as bytes,
# as dpkg-scanpackages does, leaves every entry that does not tie where it was.
(cd "$debs" && dpkg-scanpackages --multiversion . /dev/null) | perl -e '
    use strict;
    use warnings;
    local $/ = "";  # read one blank-line-separated entry at a time
    my @entries;
    while (my $text = <STDIN>) {
        $text =~ s/\n+\z//;
        my %field = $text =~ /^(Package|Version|Filename): (.*)$/mg;
        my @key = map {
            $field{$_} // die "::error::build-index.sh: no $_ field in this Packages entry:\n$text\n"
        } qw(Package Version Filename);
        push @entries, [$text, @key];
    }
    print "$_->[0]\n\n" for sort {
        $a->[1] cmp $b->[1] or $a->[2] cmp $b->[2] or $a->[3] cmp $b->[3]
    } @entries;
' > Packages

# -n omits the input filename and mtime from the gzip header. Without it Packages.gz
# differs byte-for-byte on every run even when Packages is identical, because the header
# carries the regenerated file's timestamp - which would make change detection see churn
# where there is none.
gzip -9nc Packages > Packages.gz

# Nothing named Release may exist in the directory apt-ftparchive scans, and its output must
# not land there either. Scanning the scratch directory, which holds only the two index files,
# keeps both true; the history below is why it matters.
#
# apt-ftparchive's default pattern list for `release` includes "Release" itself. That is
# right for a dists/ layout, where the per-component Release files below the one being
# generated genuinely do belong in it, and wrong for a flat repo, where the file being
# generated sits in the directory being scanned. Written the obvious way, as
# `apt-ftparchive release . > Release`, three things combine: the shell truncates the old
# file before apt-ftparchive starts, apt-ftparchive writes its header fields (only Date: is
# non-empty by default) before it walks the directory, and the walk then reaches that
# partially-written file and hashes it into its own output. The published index carried a
# self-entry of exactly 38 bytes for that reason - 38 bytes being its own Date: line. No apt
# client reads that entry, but a mirroring tool that verifies every entry in Release sees a
# size and checksum matching no file that was ever served.
#
# If apt-ftparchive fails, set -e stops the script with no Release in place. That is the safe
# direction: the caller aborts, so nothing signs or publishes a partial index.
rm -f Release
index="$work/index"
mkdir "$index"
cp Packages Packages.gz "$index/"
release_options=()
if [ -n "$suite" ]; then
    release_options=(-o "APT::FTPArchive::Release::Suite=$suite" -o "APT::FTPArchive::Release::Label=$label")
fi
# The ${...+...} form, because bash before 4.4, as macOS ships, treats an empty array as unbound
# under set -u, and the test suites run there.
(cd "$index" && apt-ftparchive ${release_options[@]+"${release_options[@]}"} release .) > "$work/Release"
mv "$work/Release" Release
# The redirection above creates the file with the caller's umask, which may be 0077, and mv
# preserves it. Only the executable bit reaches git, so this does not change what gets
# published, but the served tree should not depend on that.
chmod 644 Release

# Release is NOT reproducible: apt-ftparchive stamps a Date: field into it, so it differs
# on every run by construction. detect-changes.sh accounts for that.

# Every checksum entry in Release must describe a file that is actually being served, at the
# size AND hash claimed, and Release must never describe itself. That is the property the
# self-entry above broke, asserted here rather than in premerge.yaml so that it runs in the
# hourly publishing job too: a malformed index then fails before the signing step, instead of
# being signed and pushed.
#
# The hashes matter as much as the sizes, because apt verifies Packages against the hashes in
# Release: a wrong one there breaks `apt update` for every client, so it is worth catching
# before signing rather than after publishing.
#
# Entry lines are the ones indented by a space - Date: and the section headers are not, and a
# section header is what says which algorithm the entries under it use.
while read -r section hash size name; do
    if [ "$name" = Release ]; then
        echo "::error::Generated Release lists a checksum entry for itself (${size} bytes)." >&2
        exit 1
    fi
    if [ ! -f "$name" ]; then
        echo "::error::Generated Release lists ${name}, which is not present in the tree." >&2
        exit 1
    fi
    actual=$(wc -c < "$name" | tr -d '[:space:]')
    if [ "$actual" != "$size" ]; then
        echo "::error::Generated Release declares ${name} as ${size} bytes; it is ${actual}." >&2
        exit 1
    fi
    # An algorithm this script does not know about is reported rather than passed over in
    # silence: a skipped check that looks like a passed one is how coverage quietly shrinks.
    case $section in
        MD5Sum) tool=md5sum ;;
        SHA1) tool=sha1sum ;;
        SHA256) tool=sha256sum ;;
        SHA512) tool=sha512sum ;;
        *)
            echo "::notice::Release section '${section}' uses an algorithm this script cannot" \
                 "verify; the size of ${name} was checked but its hash was not."
            continue
            ;;
    esac
    actual_hash=$("$tool" "$name" | cut -d' ' -f1)
    if [ "$actual_hash" != "$hash" ]; then
        echo "::error::Generated Release declares ${section} for ${name} as ${hash};" \
             "it is ${actual_hash}." >&2
        exit 1
    fi
done < <(awk '/^[A-Za-z0-9-]+:$/ {section = substr($0, 1, length($0) - 1); next}
              /^ / {print section, $1, $2, $3}' Release)

# ...and it must list both index files. Without this, an empty or truncated Release passes the
# loop above by having no entries to check.
for required in Packages Packages.gz; do
    if ! awk -v want="$required" '/^ / && $3 == want {found = 1} END {exit !found}' Release; then
        echo "::error::Generated Release has no checksum entry for ${required}." >&2
        exit 1
    fi
done
