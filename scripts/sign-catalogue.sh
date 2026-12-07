#!/bin/bash
# Signs catalogue/catalogue.json with the release key in the owner's login Keychain (the same key and Keychain
# entry release.sh uses), writes catalogue/catalogue.json.sig, and checks it against the public key built into
# Patched. Bump "serial" (and "expires" when it is close) before signing: Patched never goes back to a lower serial.
# The key goes from the Keychain straight into the signer's stdin: never a variable, an argument, a file or the log.
set -euo pipefail
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"

key_service=${PATCHED_RELEASE_KEY_SERVICE:-im.patched.release-signing}
catalogue=catalogue/catalogue.json
signature=$catalogue.sig
expected_key=$(/usr/bin/sed -n 's/^    public static let publicKeyBase64 = "\([A-Za-z0-9+\/=]*\)"$/\1/p' \
    Sources/UpdateSources/CuratedCatalogue.swift)
[[ ${#expected_key} -eq 44 ]] || { printf 'Could not read the catalogue public key from CuratedCatalogue.swift.\n' >&2; exit 1; }
[[ -f "$catalogue" ]] || { printf '%s is missing.\n' "$catalogue" >&2; exit 1; }
# The catalogue's contents are checked by ./scripts/verify.sh (update-sources-checks decodes it with Patched's own
# strict decoder and checks this signature), so run that after signing.

stage=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/patched-catalogue.XXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
mkdir -p .build/packaging-module-cache
/usr/bin/xcrun swiftc -module-cache-path .build/packaging-module-cache -o "$stage/release-signing" scripts/release-signing.swift
/bin/rm -f "$signature"
if ! /usr/bin/security find-generic-password -s "$key_service" -a ed25519 -w 2> /dev/null \
        | "$stage/release-signing" sign-catalogue "$catalogue" "$signature"; then
    printf 'Could not sign %s with the release key.\n' "$catalogue" >&2
    exit 1
fi
"$stage/release-signing" verify-catalogue "$catalogue" "$signature" "$expected_key"
printf 'Signed %s. Run ./scripts/verify.sh, then commit both files and push to main.\n' "$catalogue"
