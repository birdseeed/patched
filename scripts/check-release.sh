#!/bin/bash
# Check that a published Patched release was built from the public source code.
# Usage: check-release.sh [--assets DIR] [--source DIR] [--report DIR] <version>
#   <version>      The release to check, for example 0.6.7.
#   --assets DIR   Check the files in DIR instead of downloading the release (used before publishing).
#   --source DIR   Build the last commit of this local clone instead of the release's tag on GitHub.
#   --report DIR   Also write report.json into this new folder, with checksums.txt (the files that passed) or, if they
#                  differ, the rebuilt app and its build log.
# It downloads the release, builds the same version from source in a temporary folder and compares the two. Nothing
# is installed and no certificate is needed. It needs a Mac with Apple silicon and Xcode, ideally the version in
# packaging/xcode-version.txt, at /Applications/Xcode.app: another version, or the same one in another place, produces
# a different app from the same source.
# Exit 0: the release matches the source. Exit 1: it does not. Exit 2: the check could not be done.
set -euo pipefail
scripts=$(CDPATH='' cd -- "$(/usr/bin/dirname -- "$0")" && pwd -P)
repository=https://github.com/birdseeed/patched
team=Y9352JY7U8
usage() { /usr/bin/sed -n '2,9s/^# //p' "$0"; }
stop() { printf 'Could not check the release: %s\n' "$1" >&2; exit 2; }
verdict=""
mismatch() { verdict=1; printf 'DOES NOT MATCH: %s\n' "$1" >&2; exit 1; }

assets="" source="" report="" version=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --assets|--source|--report)
            [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 2; }
            case "$1" in --assets) assets=$2;; --source) source=$2;; --report) report=$2;; esac
            shift 2;;
        --help) usage; exit 0;;
        -*) usage >&2; exit 2;;
        *) [[ -z "$version" ]] || { usage >&2; exit 2; }; version=$1; shift;;
    esac
done
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { usage >&2; exit 2; }
[[ "$(/usr/bin/uname -sm)" = "Darwin arm64" ]] || stop "it needs a Mac with Apple silicon"
if [[ -n "$assets" ]]; then assets=$(CDPATH='' cd -- "$assets" && pwd -P) || stop "no such folder for --assets"; fi
if [[ -n "$source" ]]; then source=$(CDPATH='' cd -- "$source" && pwd -P) || stop "no such folder for --source"; fi
if [[ -n "$report" ]]; then
    mkdir -- "$report" || stop "--report must be a new folder"
    report=$(CDPATH='' cd -- "$report" && pwd -P)
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/patched-check.XXXXXX")
work=$(CDPATH='' cd -- "$work" && pwd -P)
mounted=""
cleanup() {
    local status=$?
    # A command that failed unexpectedly is not a finding about the release.
    if [[ $status -ne 0 && -z "$verdict" ]]; then status=2; fi
    if [[ -n "$mounted" ]] && ! /usr/bin/hdiutil detach -quiet "$mounted" && ! /usr/bin/hdiutil detach -quiet -force "$mounted"; then
        printf 'Could not detach %s; leaving %s in place.\n' "$mounted" "$work" >&2
        exit "$status"
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT

printf '==> Release files\n'
zip="Patched-$version.zip" dmg="Patched-$version.dmg" pkg="Patched-$version.pkg"
files="$work/files"
mkdir "$files"
for name in "$zip" "$dmg" "$pkg"; do
    if [[ -n "$assets" ]]; then
        if [[ -f "$assets/$name" ]]; then cp "$assets/$name" "$files/$name"; fi
    else
        status=$(/usr/bin/curl --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 \
            --output "$files/$name" --write-out '%{http_code}' "$repository/releases/download/v$version/$name") \
            || stop "$name did not download"
        case "$status" in 200) ;; 404) rm -f "$files/$name";; *) stop "$name did not download (HTTP $status)";; esac
    fi
    # Only some releases have a .pkg.
    [[ -f "$files/$name" || "$name" = "$pkg" ]] || stop "the release has no $name"
done
(cd "$files" && /usr/bin/shasum -a 256 Patched-*) | /usr/bin/tee "$work/checksums.txt"

printf '==> Signature\n'
mkdir "$work/release"
/usr/bin/ditto -x -k "$files/$zip" "$work/release"
[[ "$(ls -A "$work/release")" = Patched.app ]] || mismatch "$zip holds something besides Patched.app"
app="$work/release/Patched.app"
requirement="=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\" and identifier \"im.patched.app\""
/usr/bin/codesign --verify --strict --deep -R "$requirement" "$app" \
    || mismatch "the app is not signed by Patched's developer (Team ID $team), or was changed after signing"
printf 'Signed by Team ID %s and unchanged since.\n' "$team"

# The disk image and package must hold exactly the app in the zip, so comparing that one app covers them all.
permissions() { (cd "$1" && for mode in 0111 0022 06000; do printf '%s\n' "$mode"; /usr/bin/find . -perm +"$mode" | LC_ALL=C /usr/bin/sort; done); }
same_app() {
    /usr/bin/diff -r "$app" "$1" > /dev/null || mismatch "the app in $2 is not the one in $zip"
    [[ "$(permissions "$app")" = "$(permissions "$1")" ]] || mismatch "the app in $2 has different file permissions from the one in $zip"
}
mkdir "$work/image"
/usr/bin/hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$work/image" "$files/$dmg" || stop "$dmg did not open"
mounted="$work/image"
[[ "$(ls -A "$mounted" | LC_ALL=C /usr/bin/sort | /usr/bin/tr '\n' ' ')" = "Applications Patched.app " \
    && "$(/usr/bin/readlink "$mounted/Applications")" = /Applications ]] \
    || mismatch "$dmg holds something besides Patched.app and the Applications link"
same_app "$mounted/Patched.app" "$dmg"
/usr/bin/hdiutil detach -quiet "$mounted" || /usr/bin/hdiutil detach -quiet -force "$mounted" || stop "$dmg did not detach"
mounted=""
printf '%s holds the same app.\n' "$dmg"
if [[ -f "$files/$pkg" ]]; then
    /usr/sbin/pkgutil --expand-full "$files/$pkg" "$work/package" || stop "$pkg did not open"
    # Nothing in it may run during installation, and it may install nothing but the app. productbuild writes the oldest
    # macOS it allows as a volume-check that only lists versions; that exact form is set aside, any other is refused.
    /usr/bin/perl -0777 -pe 's{<volume-check>\s*<allowed-os-versions>\s*<os-version min="[0-9.]+"/>\s*</allowed-os-versions>\s*</volume-check>}{}' \
        "$work/package/Distribution" > "$work/distribution.xml"
    if [[ -n "$(/usr/bin/find "$work/package" -name Scripts -not -path '*/Payload/*')" ]] \
        || /usr/bin/grep -rqiE '<(script|installation-check|volume-check|preinstall|postinstall)|system\.run|allow-external-scripts' \
            "$work/distribution.xml" "$work/package/Patched-app.pkg/PackageInfo"; then
        mismatch "$pkg runs a script when it is installed"
    fi
    [[ "$(/usr/bin/find "$work/package" -name PackageInfo -not -path '*/Payload/*')" = "$work/package/Patched-app.pkg/PackageInfo" \
        && "$(ls -A "$work/package/Patched-app.pkg/Payload")" = Patched.app ]] \
        || mismatch "$pkg installs something besides Patched.app"
    /usr/bin/grep -q 'install-location="/Applications"' "$work/package/Patched-app.pkg/PackageInfo" \
        || mismatch "$pkg does not install into /Applications"
    same_app "$work/package/Patched-app.pkg/Payload/Patched.app" "$pkg"
    # Unpacking without admin rights drops the setuid and setgid bits that an install would set, so read the package's
    # own lists for those.
    /usr/sbin/pkgutil --expand "$files/$pkg" "$work/package-lists" \
        && /usr/bin/tar -tvf "$work/package-lists/Patched-app.pkg/Payload" > "$work/modes.txt" \
        && /usr/bin/lsbom -p M "$work/package-lists/Patched-app.pkg/Bom" >> "$work/modes.txt" || stop "$pkg could not be listed"
    if /usr/bin/grep -qE '^.{3}[sS]|^.{6}[sS]' "$work/modes.txt"; then mismatch "$pkg installs a program with extra rights (setuid or setgid)"; fi
    printf '%s holds the same app and runs no scripts.\n' "$pkg"
fi

printf '==> Source\n'
if [[ -n "$source" ]]; then
    git clone --quiet --no-hardlinks "$source" "$work/source" || stop "the source did not clone"
else
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "v$version" "$repository" "$work/source" \
        || stop "the source for v$version did not download"
fi
commit=$(git -C "$work/source" rev-parse HEAD)
[[ "$(cat "$work/source/VERSION")" = "$version" ]] || mismatch "the source says it is version $(cat "$work/source/VERSION"), not $version"
printf 'Version %s, commit %s\n' "$version" "$commit"

# Use the Xcode the release was built with, if this Mac has it. A match proves the same thing with any version.
wanted=""
for list in "$work/source/packaging/xcode-version.txt" "$scripts/../packaging/xcode-version.txt"; do
    if [[ -f "$list" ]]; then read -r _ wanted < "$list"; break; fi
done
xcode_build() { DEVELOPER_DIR=$1 /usr/bin/xcodebuild -version 2> /dev/null | /usr/bin/sed -n 's/^Build version //p'; }
if [[ -z "${DEVELOPER_DIR:-}" && -n "$wanted" ]]; then
    # The usual place first: the same Xcode elsewhere builds a different app.
    for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode*.app/Contents/Developer; do
        if [[ -d "$candidate" && "$(xcode_build "$candidate")" = "$wanted" ]]; then export DEVELOPER_DIR=$candidate; break; fi
    done
fi
toolchain=$(/usr/bin/xcodebuild -version | /usr/bin/tr '\n' ' ') || stop "Xcode is not installed or not selected"
printf 'Building with %s(the release used build %s)\n' "$toolchain" "${wanted:-unknown}"
xcode_path=$(/usr/bin/xcode-select -p)
printf 'macOS %s, %s cores\n' "$(/usr/bin/sw_vers -productVersion) $(/usr/bin/sw_vers -buildVersion)" "$(/usr/sbin/sysctl -n hw.ncpu)"
xcrun swift --version 2>&1

printf '==> Build\n'
env -u SIGNING_IDENTITY -u RELEASE_TEAM_ID -u NOTARY_PROFILE /bin/bash "$work/source/scripts/build-app.sh" > "$work/build.log" 2>&1 || {
    /usr/bin/tail -40 "$work/build.log" >&2; stop "the source did not build"; }

printf '==> Compare\n'
result=0
/usr/bin/python3 -I "$scripts/compare-release-app.py" --source "$work/source" --linked "$work/source/.build/release" --team "$team" \
    --report "$work/compare.json" "$app" "$work/source/dist/Patched.app" || result=$?
if [[ -n "$report" && -f "$work/compare.json" ]]; then
    /usr/bin/python3 -I - "$work/compare.json" "$report/report.json" "$version" "$commit" "$toolchain" \
        "$(/usr/bin/sw_vers -productVersion)" <<'PY'
import json
import sys
compared, output, version, commit, toolchain, macos = sys.argv[1:]
with open(compared) as file:
    result = json.load(file)
with open(output, 'w') as file:
    json.dump({'version': version, 'sourceRepository': 'https://github.com/birdseeed/patched', 'sourceCommit': commit,
               'rebuiltWith': {'xcode': toolchain.strip(), 'macOS': macos}, **result}, file, indent=2)
    file.write('\n')
PY
    if [[ $result -eq 0 ]]; then
        cp "$work/checksums.txt" "$report/checksums.txt"
    else
        # Kept so the difference can be looked into.
        cp "$work/build.log" "$report/build.log"
        /usr/bin/ditto -c -k --keepParent "$work/source/dist/Patched.app" "$report/rebuilt.zip"
    fi
fi
case "$result" in
    0) printf '\nMATCH: Patched %s was built from commit %s.\n' "$version" "$commit";;
    1) verdict=1
       printf '\nDOES NOT MATCH: Patched %s differs from a build of commit %s.\n' "$version" "$commit"
       if [[ "$toolchain" != *"Build version ${wanted:-unknown}"* ]]; then
           printf 'This Mac used a different Xcode from the release, which can cause this on its own.\n'
       elif [[ "$xcode_path" != /Applications/Xcode.app/Contents/Developer ]]; then
           printf 'Xcode is at %s, not /Applications/Xcode.app as it was for the release. That causes this on its own.\n' "$xcode_path"
       fi;;
    *) exit 2;;
esac
exit "$result"
