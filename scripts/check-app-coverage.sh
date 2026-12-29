#!/bin/bash
# Licensed under GPL-3.0-only. See LICENSE.
#
# Tests rows of a `patched-coverage` report against the real downloads. Run it only inside the staging VM: it downloads
# and unpacks third-party software. It never installs a package and never opens an app.
#
#   check-app-coverage.sh --casks <cask.json> --patched <patched> --work <empty or missing folder> --out <results.jsonl>
#                         (--report <report.json> --list <sample|topUncertain|topPackages> [--limit <n>] | --tokens <file>)
#                         [--catalogue <user catalogue.json>] [--macos-name <Homebrew's macOS name>]
#                         [--downloads <folder>]
#
# For each cask it downloads the file (HTTPS only, at most 1.5 GB, sha256 checked), unpacks it, reads the app's bundle ID,
# Team ID, Gatekeeper result and version, then asks `patched` about a copy whose version is lowered to 0.0.1. For a zip or
# disk image it also runs `patched update --dry-run`. The untouched app is checked too, and should be up to date.
# Everything for one app is deleted before the next. Each app adds one JSON line to --out; a token that already has a
# line is skipped, so a stopped run can be continued. A failed download is tried again: use each token's last line.
#
# --catalogue tests again with entries added to the test folder's own user catalogue. --downloads uses a file named after
# the token in that folder, when there is one, instead of downloading it (for a server that refuses curl).
set -uo pipefail
export LC_ALL=en_US.UTF-8 PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

max_bytes=1500000000
usage() { /usr/bin/sed -n '4,19p' "$0" | /usr/bin/sed 's/^# \{0,1\}//' >&2; exit 2; }
fail() { printf 'check-app-coverage: %s\n' "$1" >&2; exit 1; }

casks='' report='' list='' limit=100000 tokens='' patched='' work='' out='' catalogue='' downloads='' macos_name=golden_gate
while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 ]] || usage
    case "$1" in
        --casks) casks=$2 ;; --report) report=$2 ;; --list) list=$2 ;; --limit) limit=$2 ;; --tokens) tokens=$2 ;;
        --patched) patched=$2 ;; --work) work=$2 ;; --out) out=$2 ;; --catalogue) catalogue=$2 ;; --macos-name) macos_name=$2 ;;
        --downloads) downloads=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[[ -f "$casks" && -x "$patched" && -n "$work" && -n "$out" ]] || usage
[[ "$work" == /* && "$patched" == /* ]] || fail "--work and --patched need absolute paths"
[[ "$limit" =~ ^[0-9]+$ ]] || usage
[[ -z "$catalogue" || -f "$catalogue" ]] || fail "$catalogue does not exist"
if [[ -n "$tokens" ]]; then [[ -f "$tokens" ]] || usage
else [[ -f "$report" && "$list" =~ ^(sample|topUncertain|topPackages)$ ]] || usage; fi

/bin/mkdir -p "$work" || fail "cannot make $work"
# Patched refuses paths that pass through a symlink, and `mount` prints real ones.
[[ "$(cd "$work" && pwd -P)" == "$work" ]] || fail "--work must be a real path with no symlinks"
case "$work/" in /private/*) fail "--work can't be under /private: Patched reads those paths as symlinks" ;; esac
marker="$work/.check-app-coverage"
if [[ ! -e "$marker" ]]; then
    if /bin/ls -A "$work" | /usr/bin/grep -qv -e '^\.fseventsd$' -e '^\.Trashes$' -e '^\.Spotlight-V100$'; then fail "$work is not empty"; fi
    : > "$marker"
fi
item="$work/item"      # everything for the current app
state="$work/state"    # Patched's test state, shared so that Homebrew's list is fetched once
/bin/mkdir -p "$state"
/usr/bin/touch "$out"

# Runs a command for at most $1 seconds.
limited() { /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

mounts=()
clean() {
    local mount
    for mount in ${mounts[@]+"${mounts[@]}"}; do
        /usr/bin/hdiutil detach "$mount" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$mount" -force -quiet 2>/dev/null
    done
    mounts=()
    # Never delete through a disk image that would not detach.
    if /sbin/mount | /usr/bin/grep -qF " on $item/"; then fail "a disk image is still attached under $item"; fi
    if [[ -e "$item" ]]; then
        /bin/chmod -R u+rwX "$item" 2>/dev/null
        /bin/rm -rf "$item"
    fi
    # A stopped dry run leaves a journal that would make Patched refuse the next one.
    /bin/rm -rf "$state/downloads" "$state/transactions" "$state/backups"
}
trap clean EXIT
trap 'exit 130' INT TERM

# The file's real format, from its contents.
sniff() {
    local head tail
    head=$(/usr/bin/head -c 4 "$1" | /usr/bin/xxd -p)
    tail=$(/usr/bin/tail -c 512 "$1" | /usr/bin/head -c 4 | /usr/bin/xxd -p)
    if [[ "$tail" == 6b6f6c79 ]]; then echo dmg
    elif [[ "$head" == 504b0304 ]]; then echo zip
    elif [[ "$head" == 78617221 ]]; then echo pkg
    else echo other; fi
}

# unpack <file> <new folder>
unpack() {
    local kind
    kind=$(sniff "$1")
    case "$kind" in
        zip) /bin/mkdir "$2" && limited 900 /usr/bin/ditto -x -k "$1" "$2" 2>"$item/unpack.log" ;;
        pkg) limited 900 /usr/sbin/pkgutil --expand-full "$1" "$2" >"$item/unpack.log" 2>&1 ;;
        dmg)
            /bin/mkdir "$2" || return 1
            # "Y" answers a licence shown before the image opens; without it hdiutil would wait for ever.
            printf 'Y\n' | PAGER=/bin/cat limited 300 /usr/bin/hdiutil attach "$1" -readonly -nobrowse -noautoopen -noverify \
                -mountpoint "$2" >"$item/unpack.log" 2>&1 || return 1
            mounts=("$2" ${mounts[@]+"${mounts[@]}"}) ;;
        *) printf 'not a zip, disk image or package\n' >"$item/unpack.log"; return 1 ;;
    esac
}

plist() { /usr/bin/plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null | /usr/bin/head -c 500; }

# find_app <folder> <wanted file name>: sets app_path, app_name and app_count.
find_app() {
    local found path size best=-1 info location
    app_path='' app_name='' app_count=0
    while IFS= read -r -d '' found; do
        [[ -f "$found/Contents/Info.plist" ]] || continue
        app_count=$((app_count + 1))
        if [[ -n "$2" && "$(/usr/bin/basename "$found")" == "$2" ]]; then app_path=$found; app_name=$2; best=999999999999; continue; fi
        size=$(/usr/bin/du -sk "$found" 2>/dev/null | /usr/bin/cut -f1)
        if [[ "${size:-0}" -gt $best ]]; then best=${size:-0}; app_path=$found; app_name=$(/usr/bin/basename "$found"); fi
    done < <(/usr/bin/find "$1" -name '__MACOSX' -prune -o -type d -name '*.app' -print0 -prune 2>/dev/null)
    [[ -n "$app_path" ]] && return 0
    # A package may hold the app's contents directly, with the app's name only in its install location.
    while IFS= read -r -d '' info; do
        path=$(/usr/bin/dirname "$info")
        [[ -f "$path/Payload/Contents/Info.plist" ]] || continue
        location=$(/usr/bin/xmllint --nonet --xpath 'string(/pkg-info/attribute::install-location)' "$info" 2>/dev/null)
        location=${location%/}
        [[ "$location" == *.app ]] || continue
        app_count=$((app_count + 1))
        app_path="$path/Payload"; app_name=$(/usr/bin/basename "$location")
    done < <(/usr/bin/find "$1" -name PackageInfo -type f -print0 2>/dev/null)
    [[ -n "$app_path" ]]
}

# emit <outcome> <detail> [jq --arg/--argjson pairs...]: writes the app's line. Outcomes: ok, skipped, failed.
emit() {
    local outcome=$1 detail=$2
    shift 2
    /usr/bin/jq -cn --arg token "$token" --arg url "$url" --arg caskVersion "$cask_version" --arg outcome "$outcome" \
        --arg detail "$detail" "$@" '$ARGS.named | with_entries(select(.value != ""))' >> "$out"
    printf '%s  %s  %s\n' "$token" "$outcome" "$detail" >&2
}

if [[ -n "$tokens" ]]; then queue=$(/usr/bin/head -n "$limit" "$tokens")
else queue=$(/usr/bin/jq -r --arg list "$list" --argjson limit "$limit" '.[$list][:$limit][].token' "$report") || fail "cannot read $report"; fi
[[ -n "$queue" ]] || fail "no apps to test"

# One small file per run instead of reading Homebrew's 20 MB list for every app. Values for this macOS come from
# `variations`, as they do in Patched.
printf '%s\n' "$queue" | /usr/bin/jq -R . | /usr/bin/jq -s . > "$work/wanted.json"
/usr/bin/jq -c --slurpfile wanted "$work/wanted.json" --arg platform "arm64_$macos_name" '
    ($wanted[0] | map({(.): true}) | add) as $w | .[] | select($w[.token]) | . + (.variations[$platform] // {}) |
    ([.artifacts[]? | select(.app) | {source: ([.app[] | strings][0]), target: (.target // ([.app[] | objects | .target][0]))}][0]) as $app |
    {token, url, sha256, version, source: ($app.source // ""), target: ($app.target // $app.source // "")}
' "$casks" > "$work/casks.jsonl" || fail "cannot read $casks"

while IFS= read -r token; do
    [[ -n "$token" ]] || continue
    /usr/bin/jq -e --arg token "$token" 'select(.token == $token and ((.detail // "") | startswith("download failed") | not))' "$out" >/dev/null 2>&1 && continue
    clean
    url='' cask_version=''
    record=$(/usr/bin/jq -c --arg token "$token" 'select(.token == $token)' "$work/casks.jsonl")
    if [[ -z "$record" ]]; then emit failed "not in Homebrew's list"; continue; fi
    field() { /usr/bin/jq -r --arg key "$1" '.[$key] // ""' <<<"$record"; }
    url=$(field url) cask_version=$(field version) sha=$(field sha256)
    source_name=$(/usr/bin/basename -- "$(field source)") target_name=$(/usr/bin/basename -- "$(field target)")
    if [[ "$url" != https://* ]]; then emit failed "the address is not HTTPS"; continue; fi

    /bin/mkdir -p "$item/apps" "$item/tmp"
    if [[ -n "$downloads" && "$token" =~ ^[a-z0-9][a-z0-9@+._-]*$ && -f "$downloads/$token" ]]; then
        if [[ $(/usr/bin/stat -L -f %z "$downloads/$token") -gt $max_bytes ]]; then emit skipped "larger than 1.5 GB"; continue; fi
        /bin/cp "$downloads/$token" "$item/download"; status=$? code=none
    else
        code=$(/usr/bin/curl --silent --show-error --fail --location --globoff --proto '=https' --proto-redir '=https' --max-redirs 10 \
            --connect-timeout 30 --max-time 1800 --speed-limit 10000 --speed-time 60 --retry 2 --max-filesize "$max_bytes" \
            --output "$item/download" --write-out '%{http_code}' --url "$url" 2>"$item/curl.log")
        status=$?
    fi
    if [[ $status -eq 63 ]]; then emit skipped "larger than 1.5 GB"; continue; fi
    if [[ $status -ne 0 ]]; then emit failed "download failed (curl $status, HTTP ${code:-none})"; continue; fi
    bytes=$(/usr/bin/stat -f %z "$item/download")
    actual=$(/usr/bin/shasum -a 256 "$item/download" | /usr/bin/cut -c1-64)
    checksum=matches
    if [[ "$sha" == no_check || -z "$sha" ]]; then checksum="none published"
    elif [[ "$actual" != "$sha" ]]; then emit failed "the download does not match the published sha256" --arg sha256 "$actual"; continue; fi
    format=$(sniff "$item/download")

    if ! unpack "$item/download" "$item/open"; then
        emit failed "could not unpack: $(/usr/bin/tail -n 1 "$item/unpack.log" 2>/dev/null | /usr/bin/head -c 200)" --arg format "$format"; continue
    fi
    if ! find_app "$item/open" "$source_name"; then
        # Some downloads hold a package or disk image instead of the app.
        nested=$(/usr/bin/find "$item/open" -maxdepth 3 -type f \( -iname '*.pkg' -o -iname '*.dmg' \) -print -quit 2>/dev/null)
        if [[ -z "$nested" ]] || ! unpack "$nested" "$item/open2" || ! find_app "$item/open2" "$source_name"; then
            emit skipped "no app inside the download" --arg format "$format"; continue
        fi
        format="$format holding $(sniff "$nested")"
    fi
    # A link here could point outside the test folder, and the version is rewritten through it below.
    if [[ -L "$app_path" || -L "$app_path/Contents" || -L "$app_path/Contents/Info.plist" || ! -f "$app_path/Contents/Info.plist" ]]; then emit failed "the app is not a normal bundle"; continue; fi
    expected=''
    [[ -n "$source_name" && "$app_name" != "$source_name" ]] && expected=$source_name     # another app was tested
    [[ -n "$target_name" && "$app_count" -ge 1 && "$app_name" == "$source_name" ]] && app_name=$target_name

    # Facts about the untouched app.
    bundle_id=$(plist "$app_path" CFBundleIdentifier) short_version=$(plist "$app_path" CFBundleShortVersionString)
    build=$(plist "$app_path" CFBundleVersion) feed=$(plist "$app_path" SUFeedURL) ed_key=$(plist "$app_path" SUPublicEDKey)
    team=$(/usr/bin/codesign -dv "$app_path" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p' | /usr/bin/head -n 1)
    [[ "$team" == "not set" ]] && team=''
    gatekeeper=$(limited 300 /usr/sbin/spctl -a -vv "$app_path" 2>&1 | /usr/bin/sed "s|^.*: \(accepted\)|\1|; s|^.*: \(rejected\)|\1|" | /usr/bin/tr '\n' ' ' | /usr/bin/head -c 300)
    electron=''
    [[ -f "$app_path/Contents/Resources/app-update.yml" ]] && electron=yes

    # The older copy Patched is asked about.
    copy="$item/apps/$app_name"
    if ! /usr/bin/ditto "$app_path" "$copy" 2>"$item/unpack.log"; then emit failed "could not copy the app"; continue; fi
    /bin/chmod -R u+rwX "$copy" 2>/dev/null
    for key in CFBundleShortVersionString CFBundleVersion; do
        /usr/bin/plutil -replace "$key" -string 0.0.1 "$copy/Contents/Info.plist" 2>"$item/unpack.log"
    done
    if [[ "$(plist "$copy" CFBundleShortVersionString)" != 0.0.1 || "$(plist "$copy" CFBundleVersion)" != 0.0.1 ]]; then
        emit failed "could not lower the copy's version"; continue
    fi

    if [[ -n "$catalogue" ]]; then /bin/cp "$catalogue" "$state/catalogue.json" || fail "cannot copy $catalogue"; else /bin/rm -f "$state/catalogue.json"; fi
    check=$(limited 300 "$patched" check --json --app "$copy" --state-root "$state" 2>"$item/check.log" | /usr/bin/jq -c '.[0] // empty' 2>/dev/null)
    if [[ -z "$check" ]]; then emit failed "patched check gave no answer: $(/usr/bin/head -c 200 "$item/check.log")" --arg bundleID "$bundle_id" --arg teamID "$team"; continue; fi

    # The version just downloaded should count as up to date; anything else is an update Patched would offer for ever.
    current=''
    if [[ "$app_path" == *.app ]]; then
        current=$(limited 300 "$patched" check --json --app "$app_path" --state-root "$state" 2>/dev/null | /usr/bin/jq -r '.[0].status // empty' 2>/dev/null)
        [[ -n "$current" ]] || current=error
    fi

    dry_run=null
    if [[ "$format" == zip || "$format" == dmg ]]; then
        dry_run=$(limited 2400 "$patched" update "$copy" --dry-run --json --state-root "$state" 2>"$item/update.log" | /usr/bin/jq -c 'if type == "array" then .[0] else . end' 2>/dev/null)
        # A refusal is an answer; no JSON at all means Patched crashed or ran out of time.
        if [[ -z "$dry_run" ]]; then emit failed "the dry run gave no answer: $(/usr/bin/head -c 200 "$item/update.log")" --arg bundleID "$bundle_id" --arg teamID "$team" --argjson check "$check"; continue; fi
    fi

    emit ok "" --arg bytes "$bytes" --arg checksum "$checksum" --arg format "$format" --arg app "$app_name" --arg expectedApp "$expected" --arg appsFound "$app_count" \
        --arg bundleID "$bundle_id" --arg teamID "$team" --arg version "$short_version" --arg build "$build" --arg gatekeeper "$gatekeeper" \
        --arg sparkleFeed "$feed" --arg sparkleKey "$ed_key" --arg electron "$electron" --arg currentStatus "$current" --argjson check "$check" --argjson dryRun "$dry_run"
done <<<"$queue"
