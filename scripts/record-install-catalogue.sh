#!/bin/bash
# Reads who really signs an app, for an entry in catalogue/install-catalogue.json. For each Homebrew cask named, it
# downloads the current release, and prints one JSON line with what the app itself says: its bundle ID, the Team ID on
# its signature, Apple's notarisation verdict, its version and its category. It also writes the app's icon as a PNG.
#
# A cask that installs a package is read without installing it: the package is unpacked, and its line also says who
# signed the package, Apple's verdict on it, where it puts the app, and whether it carries scripts.
#
#   scripts/record-install-catalogue.sh <output folder> <cask> [<cask> ...]
#
# Run it in the staging VM. It opens and installs nothing, and deletes each download once it has been read. The Team ID
# must come from here, never from memory or a web page: it is what a first install is checked against. Compare it with
# the developer's own site or an older release before trusting a new one.
set -uo pipefail
[[ $# -ge 2 ]] || { printf 'usage: %s <output folder> <cask> [<cask> ...]\n' "$0" >&2; exit 2; }
out=$1; shift
mkdir -p "$out/icons"
work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/patched-record.XXXXXX")
mount=$work/mnt
mkdir "$mount"
cleanup() { /usr/bin/hdiutil detach "$mount" -force > /dev/null 2>&1; /bin/chmod -R u+w "$work" 2> /dev/null; /bin/rm -rf "$work"; }
trap cleanup EXIT

case $(/usr/bin/sw_vers -productVersion) in
    14.*) release=sonoma ;; 15.*) release=sequoia ;; 26.*) release=tahoe ;; *) release=golden_gate ;;
esac
[[ $(/usr/bin/uname -m) == arm64 ]] && release=arm64_$release

# plutil reports a missing key on standard output, so its text counts only when it succeeds.
read_key() { local value; value=$(/usr/bin/plutil -extract "$1" raw -o - "$2" 2> /dev/null) && printf '%s' "$value"; }
json() { read_key "$1" "$work/cask.json"; }
# A cask's value for this macOS version and processor, or its general one.
field() { json "variations.$release.$1" || json "$1"; }
info() { read_key "$2" "$1/Contents/Info.plist"; }
# From `file`, because `lipo` needs the developer tools, which the staging VM doesn't have.
processors() { /usr/bin/file -b "$1" | /usr/bin/grep -oE 'x86_64|arm64' | /usr/bin/sort -u | /usr/bin/paste -sd ' ' -; }
# Folders too: a helper app or framework that carries them is refused as a file is.
remove_finder_data() {
    local name
    /bin/chmod -R u+w "$1"
    for name in com.apple.FinderInfo com.apple.ResourceFork; do
        /usr/bin/find "$1" ! -type l -xattrname "$name" -exec /usr/bin/xattr -d "$name" {} + 2> /dev/null
    done
}
# For an app whose icon isn't an .icns file: the one macOS shows for it, 128 pixels across.
draw_icon() {
    /usr/bin/osascript -l JavaScript - "$1" "$2" <<'JS'
ObjC.import('AppKit');
function run(argv) {
    const icon = $.NSWorkspace.sharedWorkspace.iconForFile(argv[0]);
    const rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
        null, 128, 128, 8, 4, true, false, $.NSDeviceRGBColorSpace, 0, 0);
    $.NSGraphicsContext.saveGraphicsState;
    $.NSGraphicsContext.setCurrentContext($.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep));
    icon.drawInRect($.NSMakeRect(0, 0, 128, 128));
    $.NSGraphicsContext.restoreGraphicsState;
    rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({})).writeToFileAtomically(argv[1], true);
}
JS
}
quote() { printf '"%s"' "$(printf '%s' "$1" | /usr/bin/tr -d '\000-\037' | /usr/bin/sed 's/\\/\\\\/g; s/"/\\"/g')"; }

# Where a package puts an app: its component's install location, and the app's place in the payload.
installed_path() {
    local component=${1%%/Payload/*} location
    location=$(/usr/bin/xmllint --xpath 'string(/pkg-info/attribute::install-location)' "$component/PackageInfo" 2> /dev/null)
    printf '/%s/%s' "$location" "${1#*/Payload/}" | /usr/bin/tr -s /
}

# Sets `app` and the package facts from the package at "$1". The app is the largest one it puts straight in /Applications.
# A package can hold a copy for each processor, and install the one that suits the Mac: then the Apple silicon one is read,
# and `archs` lists the processors of all of them.
read_package() {
    local output found size place best=0 names=''
    output=$(/usr/sbin/pkgutil --check-signature "$1" 2>&1) || { echo "the package's signature does not verify: ${output//$'\n'/ }"; return 1; }
    installer=$(/usr/bin/sed -n 's/^ *1\. //p' <<< "$output" | /usr/bin/head -n 1)
    installer_team=$(/usr/bin/sed -n 's/^Developer ID Installer: .*(\([A-Z0-9]\{10\}\))$/\1/p' <<< "$installer")
    installer_verdict=$(/usr/sbin/spctl --assess --type install -vv "$1" 2>&1 | /usr/bin/sed -n 's/^source=//p')
    /usr/sbin/pkgutil --expand-full "$1" "$work/expanded" > /dev/null 2>&1 || { echo "cannot unpack the package"; return 1; }
    scripts=$(/usr/bin/find "$work/expanded" -maxdepth 4 \( -name preinstall -o -name postinstall \) ! -path '*/Payload/*' | /usr/bin/wc -l | /usr/bin/tr -d ' ')
    components=$(/usr/bin/find "$work/expanded" -maxdepth 2 -name PackageInfo | /usr/bin/wc -l | /usr/bin/tr -d ' ')
    while IFS= read -r found; do
        place=$(installed_path "$found")
        [[ $place =~ ^/Applications/[^/]+\.app$ ]] || continue
        names+=$place$'\n'; size=$(/usr/bin/du -sk "$found" | /usr/bin/cut -f1)
        (( size > best )) && { best=$size; app=$found; path=$place; }
    done < <(/usr/bin/find "$work/expanded" -name '*.app' -type d -prune)
    [[ -n $app ]] || { echo "the package puts no app in /Applications"; return 1; }
    while IFS= read -r found; do
        [[ $(installed_path "$found") == "$path" ]] || continue
        size=$(processors "$found/Contents/MacOS/$(info "$found" CFBundleExecutable)")
        archs+=" $size"
        [[ $size == *arm64* ]] && app=$found
    done < <(/usr/bin/find "$work/expanded" -name '*.app' -type d -prune)
    archs=$(/usr/bin/tr ' ' '\n' <<< "$archs" | /usr/bin/grep . | /usr/bin/sort -u | /usr/bin/paste -sd ' ' -)
    names=$(/usr/bin/sort -u <<< "$names" | /usr/bin/grep .)
    # Each part's own identifier and version, and whether the package names the app's bundle ID (if not, it needs `packageID`).
    while IFS= read -r found; do
        parts+="$(/usr/bin/xmllint --xpath 'concat(/pkg-info/attribute::identifier, " ", /pkg-info/attribute::version)' "$found" 2> /dev/null); "
    done < <(/usr/bin/find "$work/expanded" -maxdepth 2 -name PackageInfo)
    names_app=false
    /usr/bin/find "$work/expanded" -maxdepth 2 \( -name PackageInfo -o -name Distribution \) -exec /usr/bin/xmllint --xpath '//bundle/attribute::id' {} \; 2> /dev/null \
        | /usr/bin/grep -qF "\"$(info "$app" CFBundleIdentifier)\"" && names_app=true
    [[ $names != *$'\n'* ]] || echo "several apps in the package (${names//$'\n'/, }), took $path"
}

record() {
    local cask=$1 url sha version file app apps identity team verdict icon problem package='' installer='' installer_team='' installer_verdict='' scripts='' components='' path='' archs='' parts='' names_app=''
    /usr/bin/curl -fsSL --retry 2 -o "$work/cask.json" "https://formulae.brew.sh/api/cask/$cask.json" || { echo "no such cask"; return 1; }
    url=$(field url); sha=$(field sha256); version=$(field version)
    [[ $url == https://* ]] || { echo "no https download"; return 1; }
    file=$work/download
    /usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 -m 1800 -o "$file" "$url" || { echo "download failed: $url"; return 1; }
    if [[ $sha != no_check ]]; then
        [[ $(/usr/bin/shasum -a 256 "$file" | /usr/bin/cut -d' ' -f1) == "$sha" ]] || { echo "checksum differs"; return 1; }
    fi
    mkdir -p "$work/app"
    if [[ $(/usr/bin/head -c 2 "$file") == PK ]]; then
        /usr/bin/ditto -x -k "$file" "$work/app" || { echo "cannot unzip"; return 1; }
        apps=$work/app
    elif /usr/bin/hdiutil attach "$file" -nobrowse -noautoopen -readonly -mountpoint "$mount" < <(yes) > /dev/null 2>&1; then
        apps=$mount
    elif [[ $(/usr/bin/head -c 4 "$file") == xar! ]]; then
        apps=$file
    else
        echo "not a zip, a disk image or a package"; return 1
    fi
    # The package a cask names, when it installs one and no app.
    if [[ $(/usr/bin/tr -d ' \n' < "$work/cask.json") != *'"app":['* ]]; then
        package=$(/usr/bin/tr '\n' ' ' < "$work/cask.json" | /usr/bin/grep -oE '"pkg": *\[ *"[^"]+\.pkg"' | /usr/bin/head -n 1 | /usr/bin/sed 's/^.*\[ *"//; s/"$//')
    fi
    app=''
    if [[ -n $package ]]; then
        [[ $apps == "$file" ]] || file=$(/usr/bin/find "$apps" -name "${package##*/}" -type f | /usr/bin/head -n 1)
        [[ -n $file ]] || { echo "no ${package##*/} in the download"; return 1; }
        read_package "$file" || return 1
    else
        app=$(/usr/bin/find "$apps" -maxdepth 3 -name '*.app' -type d -prune ! -path '*/__MACOSX/*' | /usr/bin/head -n 2)
    fi
    [[ -n $app ]] || { echo "no app in the download"; return 1; }
    [[ $app != *$'\n'* ]] || { echo "more than one app: ${app//$'\n'/, }"; app=${app%%$'\n'*}; }
    # As Patched does: from a copy, without the Finder information and resource forks that no signature covers.
    /usr/bin/ditto "$app" "$work/copy/${app##*/}" || { echo "cannot copy the app"; return 1; }
    app=$work/copy/${app##*/}
    remove_finder_data "$app"
    problem=$(/usr/bin/codesign --verify --strict --deep "$app" 2>&1) || { echo "the signature does not verify: ${problem//$'\n'/ }"; return 1; }
    identity=$(/usr/bin/codesign -dvv "$app" 2>&1)
    team=$(/usr/bin/sed -n 's/^TeamIdentifier=//p' <<< "$identity")
    verdict=$(/usr/sbin/spctl --assess --type execute -vv "$app" 2>&1 | /usr/bin/sed -n 's/^source=//p')
    icon=$(info "$app" CFBundleIconFile); icon=${icon%.icns}
    if [[ -n $icon && -f $app/Contents/Resources/$icon.icns ]]; then
        /usr/bin/sips -s format png -Z 128 "$app/Contents/Resources/$icon.icns" --out "$out/icons/$(info "$app" CFBundleIdentifier).png" > /dev/null 2>&1
    else
        draw_icon "$app" "$out/icons/$(info "$app" CFBundleIdentifier).png" > /dev/null 2>&1
    fi
    {
        printf '{"cask":%s,' "$(quote "$cask")"
        printf '"file":%s,' "$(quote "$(/usr/bin/basename "$app")")"
        printf '"bundleID":%s,' "$(quote "$(info "$app" CFBundleIdentifier)")"
        printf '"teamID":%s,' "$(quote "$team")"
        printf '"authority":%s,' "$(quote "$(/usr/bin/sed -n 's/^Authority=//p' <<< "$identity" | /usr/bin/head -n 1)")"
        printf '"gatekeeper":%s,' "$(quote "$verdict")"
        printf '"caskVersion":%s,' "$(quote "$version")"
        printf '"version":%s,' "$(quote "$(info "$app" CFBundleShortVersionString)")"
        printf '"build":%s,' "$(quote "$(info "$app" CFBundleVersion)")"
        printf '"minimumSystem":%s,' "$(quote "$(info "$app" LSMinimumSystemVersion)")"
        [[ -n $archs ]] || archs=$(processors "$app/Contents/MacOS/$(info "$app" CFBundleExecutable)")
        printf '"processors":%s,' "$(quote "$archs")"
        printf '"sparkleFeed":%s,' "$(quote "$(info "$app" SUFeedURL)")"
        printf '"category":%s,' "$(quote "$(info "$app" LSApplicationCategoryType)")"
        if [[ -n $package ]]; then
            printf '"package":%s,' "$(quote "$package")"
            printf '"installer":%s,' "$(quote "$installer")"
            printf '"installerTeamID":%s,' "$(quote "$installer_team")"
            printf '"installerGatekeeper":%s,' "$(quote "$installer_verdict")"
            printf '"installPath":%s,' "$(quote "$path")"
            printf '"components":%s,"scripts":%s,' "$components" "$scripts"
            printf '"packageIDs":%s,"namesApp":%s,' "$(quote "${parts%; }")" "$names_app"
        fi
        printf '"megabytes":%s}\n' "$(($(/usr/bin/stat -f %z "$file") / 1000000))"
    } >> "$out/recorded.jsonl"
    echo "recorded, Team ID $team, $verdict"
}

for cask in "$@"; do
    printf '%s: %s\n' "$cask" "$(record "$cask")"
    /usr/bin/hdiutil detach "$mount" -force > /dev/null 2>&1
    # Some packages hold read-only folders, which rm can't empty.
    /bin/chmod -R u+w "$work" 2> /dev/null
    /bin/rm -rf "$work/app" "$work/copy" "$work/expanded" "$work/download" "$work/cask.json"
done
