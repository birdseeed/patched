#!/bin/bash
# Signs catalogue/catalogue.json, security-fixes.json, github-apps.json and install-catalogue.json with the release
# key in the owner's login Keychain (the same key and Keychain entry release.sh uses), writes each one's .sig, and checks it against the
# public key built into Patched. Bump "serial" (and "expires" when it is close) in a file you changed before signing:
# Patched never goes back to a lower serial. A file whose committed .sig still verifies is left alone: CryptoKit's
# Ed25519 signatures are randomised, so signing unchanged bytes again would only churn the .sig.
# The key goes from the Keychain straight into the signer's stdin: never a variable, an argument, a file or the log.
set -euo pipefail
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"

key_service=${PATCHED_RELEASE_KEY_SERVICE:-im.patched.release-signing}
expected_key=$(/usr/bin/sed -n 's/^    public static let publicKeyBase64 = "\([A-Za-z0-9+\/=]*\)"$/\1/p' \
    Sources/UpdateSources/CuratedCatalogue.swift)
[[ ${#expected_key} -eq 44 ]] || { printf 'Could not read the catalogue public key from CuratedCatalogue.swift.\n' >&2; exit 1; }
for file in catalogue/catalogue.json catalogue/security-fixes.json catalogue/github-apps.json catalogue/install-catalogue.json; do
    [[ -f "$file" ]] || { printf '%s is missing.\n' "$file" >&2; exit 1; }
done
# The catalogue's contents are checked by ./scripts/verify.sh (update-sources-checks decodes it with Patched's own
# strict decoder and checks this signature), so run that after signing.

stage=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/patched-catalogue.XXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
mkdir -p .build/packaging-module-cache
/usr/bin/xcrun swiftc -module-cache-path .build/packaging-module-cache -o "$stage/release-signing" scripts/release-signing.swift
# file, signing command, verifying command
for entry in "catalogue/catalogue.json sign-catalogue verify-catalogue" \
             "catalogue/security-fixes.json sign-security-fixes verify-security-fixes" \
             "catalogue/github-apps.json sign-github-apps verify-github-apps" \
             "catalogue/install-catalogue.json sign-install-catalogue verify-install-catalogue"; do
    read -r file sign_command verify_command <<< "$entry"
    signature=$file.sig
    if [[ -f "$signature" ]] && "$stage/release-signing" "$verify_command" "$file" "$signature" "$expected_key" > /dev/null 2>&1; then
        printf '%s is unchanged: its signature still verifies.\n' "$file"
        continue
    fi
    /bin/rm -f "$signature"
    if ! /usr/bin/security find-generic-password -s "$key_service" -a ed25519 -w 2> /dev/null \
            | "$stage/release-signing" "$sign_command" "$file" "$signature"; then
        printf 'Could not sign %s with the release key.\n' "$file" >&2
        exit 1
    fi
    "$stage/release-signing" "$verify_command" "$file" "$signature" "$expected_key"
    printf 'Signed %s.\n' "$file"
done
printf 'Run ./scripts/verify.sh, then commit the files and their .sig files and push to main.\n'
