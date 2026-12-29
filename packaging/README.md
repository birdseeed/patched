# Local app packaging

Run these commands from the repository root on macOS 13 or later with Apple's
command line developer tools installed. The package uses only the Apple SDK and
has no external Swift package dependencies.

```sh
swift build
/bin/bash scripts/build-app.sh
open dist/Patched.app
```

The default configuration is release, with optimized binaries and no separate
dSYM debug-symbol artifacts (`-debug-info-format none`). `--configuration debug`
provides a faster, debuggable local build. `--universal` builds both arm64 and x86_64 with SwiftPM's `--arch`
options. `--output-dir .build/packaging-example` changes the output directory;
output directories must be inside this repository. The app contains the
`PatchedApp` product as `Contents/MacOS/Patched` and the `patched` product as
`Contents/Helpers/patched`. `VERSION` supplies the display version and
`git rev-list --count HEAD` supplies the bundle build number. The copyright notice
is "Copyright © 2026 Patched Limited. Licensed under the GNU GPL version 3."
Compiler module caches and tool temporary files, including universal debug-symbol
generation, stay under `.build/packaging-module-cache` and `.build/packaging-tmp`.

If an already confined agent environment cannot start SwiftPM's nested manifest
sandbox (`sandbox_apply: Operation not permitted`), prefix a build or verification
command with `PACKAGING_DISABLE_SWIFTPM_SANDBOX=1`. This passes the fixed
`--disable-sandbox` build option for that invocation only. Normal builds retain
SwiftPM's sandbox; the override does not change package dependencies or settings.

With no `SIGNING_IDENTITY`, the build uses an ad-hoc signature with hardened
runtime and no signing timestamp. This is a locally signed build, without an
Apple Developer ID certificate or notarisation. To open a downloaded archive,
unzip it and try opening Patched first. If macOS blocks it, go to System Settings
> Privacy & Security > Open Anyway, then confirm Open. Only do this for a copy
whose source you trust. Apple's current instructions are at
[Open a Mac app from an unknown developer](https://support.apple.com/en-gb/102445).

`Patched.entitlements` is deliberately an empty dictionary. There are no
entitlements to grant: the app uses normal user permissions to read and replace
apps the user can manage. App Sandbox is omitted because the updater must write
to `/Applications` using the current user's permissions. It does not request JIT,
unsigned executable
memory, disabled library validation or debugging permissions. Hardened runtime
is enabled by the `codesign --options runtime` flag on both the nested CLI and
the app; it is not an entitlement. The nested CLI is signed before its containing
app with the identifier `im.patched.cli`, and both signatures are verified strictly.
The runtime flag is `0x10000`; an ad-hoc signature also requires the `0x2` ad-hoc
bit, so its exact displayed flags are `0x10002(adhoc,runtime)`. The verifier accepts
only that combination or the certificate-signed `0x10000(runtime)` combination.

Create a local release archive, checksum and signature with:

```sh
/bin/bash scripts/release.sh
(cd dist && shasum -a 256 -c Patched-0.7.1.zip.sha256)
(cd dist && shasum -a 256 -c Patched-0.7.1.dmg.sha256)
```

This produces `dist/Patched-<version>.zip`, `.zip.sha256` and `.zip.sig`, and a
disk image `dist/Patched-<version>.dmg` with `.dmg.sha256`. It does not publish
anything. The archive keeps the outer `Patched.app` directory.

The disk image is for first installs and Homebrew: a compressed read-only (UDZO)
image, volume name "Patched", holding the same final `Patched.app` as the zip (the
stapled app, when notarised) and an `Applications` link to `/Applications`, so the
app can be dragged across. There is no background image or window layout. It is
made with `hdiutil` from a folder in the release stage under `.build`. With
`SIGNING_IDENTITY` the image itself is signed with that identity and a timestamp,
its certificate team must equal `RELEASE_TEAM_ID` and its Authority must be
Developer ID Application, and with `NOTARY_PROFILE` it is notarised (status
`Accepted` required, as for the zip), stapled and validated. Every image is then
attached read-only in the stage: the app on it must verify strictly, be version
`VERSION` and, when a Team ID is pinned, satisfy the same release requirement as
the zip's app. It is always detached again, also when a step fails. An ad-hoc
build gets an unsigned, unnotarised image. Self-update never uses the disk image;
it accepts only the Ed25519-signed zip. Every step happens in the stage before
anything is moved into the output folder, and a `.sig`, `.dmg` or `.dmg.sha256`
left by an earlier build is removed before the new files are moved in.

The `.sig` is Patched's self-update anchor: an Ed25519 signature over the final zip
bytes, as one line of base64 (64 bytes). The private key is a generic password in
the login Keychain, service `im.patched.release-signing`, account `ed25519`, holding
the base64 raw 32-byte `Curve25519.Signing` private key. Before building, the script
checks only that the item exists, and refuses to produce release artifacts if it is
missing. After the zip is final it compiles `scripts/release-signing.swift`, pipes the
key from `security find-generic-password -w` straight into it (the key is never in a
variable, argument, file or log), writes the `.sig`, and verifies it against the
public key built into Patched (`PatchedReleaseKey.publicKeyBase64` in
`Sources/UpdateInstaller/SelfUpdate.swift`). A signature that does not verify
against that key stops the release. macOS may ask to allow `security` to read the
item.

`--unsigned-for-testing` builds the zip, the disk image and their checksums without
the Keychain, without a `.sig` and with an unsigned image; Patched never installs
such a zip. For the packaging checks only,
`PATCHED_RELEASE_KEY_SERVICE` and `PATCHED_RELEASE_KEYCHAIN` point at a throwaway key
in a throwaway keychain, and `PATCHED_RELEASE_PUBLIC_KEY_OVERRIDE` names its public
key; the override is refused for the real service. Upload all five files to the
GitHub release: the app accepts only assets named exactly `Patched-<version>.zip`
and `Patched-<version>.zip.sig` on that release, and the disk image is for people
installing by hand or through Homebrew. Later, with an
existing Developer ID Application identity and an existing notarytool keychain
profile, use exactly these environment variables:

```sh
SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
NOTARY_PROFILE='your-existing-notarytool-profile' \
  /bin/bash scripts/release.sh
```

`SIGNING_IDENTITY` can also be the certificate hash. The build signs with hardened
runtime and a timestamp whenever a signing identity is supplied. The release
script rejects a nonempty `NOTARY_PROFILE` without `SIGNING_IDENTITY` before
building. When notarisation is requested it also requires the resulting
signature's Authority to be Developer ID Application, then submits with
`xcrun notarytool submit --keychain-profile ... --wait --output-format json`.
Only a parsed status of `Accepted` permits stapling, validation, rebuilding the
zip and writing the checksum. A missing or rejected status aborts the release;
it never falls back to an unnotarised archive. Without `NOTARY_PROFILE`, it
creates a local zip without notarisation. Credentials stay in the
existing keychain profile. Notarised or not, every release zip is also signed with
the release key as above.

The command-line check schedule is optional and requires an explicit command:

```sh
/bin/bash scripts/schedule.sh install --app /Applications/Patched.app
/bin/bash scripts/schedule.sh status
/bin/bash scripts/schedule.sh remove
```

Install first verifies the app's code signature strictly and requires its bundle
identifier to be `im.patched.app`, before creating any LaunchAgent directories or
files. It then writes `~/Library/LaunchAgents/im.patched.check.plist` and bootstraps
it for the current login session. Every 3 hours (`StartInterval` 10800 seconds) it runs the packaged CLI with `check
--json`; it does not install updates. The app has its own in-app schedule (on open and every 3
hours while it runs) with notifications, so this agent is only for checks without the app open. Output and errors go to
`~/Library/Logs/Patched/check.log` and `check-error.log`. Launchd appends each
run's JSON output to `check.log`, so it contains multiple JSON documents over
time, not a single JSON document or a separate notification system. Removal
unloads the agent and removes its plist, leaving the logs available.

To keep these logs bounded, periodically (for example monthly) unload the
schedule, truncate the two existing regular log files, then reinstall it:

```sh
/bin/bash scripts/schedule.sh remove
for log_file in "$HOME/Library/Logs/Patched/check.log" "$HOME/Library/Logs/Patched/check-error.log"; do
  if [ -f "$log_file" ] && [ ! -L "$log_file" ]; then : > "$log_file"; fi
done
/bin/bash scripts/schedule.sh install --app /Applications/Patched.app
```

This discards previous log contents; afterwards the files retain only output
since truncation. Copy them elsewhere first if that history is needed. No
automatic rotation is installed.

To inspect a schedule safely, use `--target-dir .build/packaging-schedule` with
any of the three actions. This repository-only test mode renders, lints, reports
or removes that custom plist. It never runs launchctl or creates real log folders.
An arbitrary `--app` path is XML escaped, including spaces and special characters.
The automated gate uses this mode, checks the ad-hoc bundle and nested CLI,
checks usage without scanning applications, and verifies a local zip round trip:

```sh
/bin/bash scripts/verify-packaging.sh
```

The default gate builds for the host architecture. Add `--universal` to forward
the universal build option to both the app and release scripts and require
arm64 and x86_64 slices in both packaged executables and the extracted archive:

```sh
/bin/bash scripts/verify-packaging.sh --universal
```

Both modes require empty signed entitlements and the expected signing
identifiers, and check that a notarisation request without a signing identity
fails before creating output artifacts. They also check release signing with a
throwaway key in a throwaway keychain: a missing key is refused before building, a
key that is not the one built into Patched is refused after signing with no zip
left behind, the public-key override is refused for the real service, a signed
release's `.sig` verifies with the throwaway key and not with the real one or over
a changed zip, and `--unsigned-for-testing` produces no `.sig`. For both the
throwaway-key and unsigned releases they check the disk image: its checksum, UDZO
format, volume name, exactly `Patched.app` and an `Applications` link to
`/Applications` when mounted, the app's version and `codesign --verify --strict
--deep`; a stale image and a checksum symlink from an earlier build are replaced,
and a refused release leaves no image behind. The owner's real
Keychain item is never read. Verification never uses notarisation
credentials or installs the app or a real LaunchAgent.

## Release checklist

Work through these in order for every release. `X` is the new version, for
example `0.6.5`.

1. **Bump the version.** Set `VERSION` to `X` and update the version in the
   `dist/Patched-X.*` paths in this README. Commit on a `release/X` branch.
2. **Sign the catalogue, if it changed.** If `catalogue/catalogue.json`,
   `catalogue/security-fixes.json`, `catalogue/github-apps.json` or `catalogue/install-catalogue.json` changed
   since the last release, bump that
   file's `serial` (and `expires` if it is close), then run
   `/bin/bash scripts/sign-catalogue.sh` (it signs all four) and commit each file
   with its `.sig`. Patched never accepts a lower serial.
3. **Verify.** Run `./scripts/verify.sh` and get it green. Run it on its own, not
   alongside another verify: parallel runs cause false Vision failures.
4. **Build, sign and notarise:**

   ```sh
   SIGNING_IDENTITY="Developer ID Application: Andrew Bridson (Y9352JY7U8)" \
   RELEASE_TEAM_ID=Y9352JY7U8 NOTARY_PROFILE=patched-notary \
   /bin/bash scripts/release.sh
   ```

   It stops if this Mac's Xcode isn't the one in `packaging/xcode-version.txt`,
   which tells people which Xcode rebuilds the release. Update that file, commit
   it and run again.

   Add `INSTALLER_IDENTITY="Developer ID Installer: Andrew Bridson (Y9352JY7U8)"`
   to also build the `.pkg` for organisations. It needs that certificate, which
   is separate from Developer ID Application; without it the release has no
   `.pkg` and `docs/organisations/README.md` still works with the disk image.

   This writes `dist/Patched-X.zip`, `.zip.sha256`, `.zip.sig`, `.dmg` and
   `.dmg.sha256`. Check them with `shasum -a 256 -c` as shown above.
5. **Test the signed build on the staging VM and on Andy's Mac.** Every
   release, before anything is published (Andy, 13 December 2026). Install the
   `dist/Patched-X` build in the Parallels VM "macOS - Staging" and run
   through what the release changes, plus a normal
   check and update. Handle the VM without Andy: he does not want to be
   involved in VM testing, so never ask him for its password or clicks; note
   anything that needs an admin password there as not covered. Then Andy tests
   the same build by hand on his own Mac. Fix anything either test finds,
   rebuild, and test again before going on.
6. **Merge `release/X` into `main`** in this repository.
7. **Export to the public repository.** Clone `birdseeed/patched` fresh, then
   run `RELEASE_TAG=vX scripts/export-public.sh <release commit> <dest-dir>`
   (with `PUBLIC_AUTHOR` set) from this repository and copy the exported tree
   over the clone. The export refuses to run unless the exported `VERSION` is
   `X`, so the public source always names the release it backs. The export needs the
   gitignored `scripts/scan-internal.local`; add any new, deliberate public
   strings to `scripts/scan-internal.allow`. Commit as `Release X: <summary>`
   and push to `main`.
8. **GitHub release.** First run
   `scripts/check-release-version.sh vX <public clone>`: it fails unless this
   repository's `VERSION`, the public clone's `VERSION`, its `Release X:`
   commit and the five `dist` assets all match `vX`. Do not create the release
   until it passes. Then check that the files can be rebuilt from the public
   source, before anyone can download them:
   `/bin/bash <public clone>/scripts/check-release.sh --assets dist --source <public clone> X`.
   It must end in `MATCH`. If it doesn't, don't publish: something in the build
   isn't in the public source. Then create `vX` on `birdseeed/patched` with all five `dist`
   assets (and the `.pkg` with its `.sha256`, if built) and the release notes, and mark it as latest. The notes' Update
   section starts "Patched will offer this update in its menu." with no
   version qualifier: everyone is on a self-updating version (Andy,
   8 December 2026), so never write "If you're on 0.1.3 or later" or any
   other reference to older versions.
9. **Homebrew.** In `birdseeed/homebrew-patched`, set `version` and `sha256`
   (of the `.dmg`) in `Casks/patched.rb`, then commit and push.
10. **Update patched.im.** The site source is the private website repository. Follow the
   "Releasing a new Patched version" steps in its `AGENTS.md`: version, release
   notes, features copy, download URL in `worker/index.mjs`, disk image size and
   sitemap dates. Update the roadmap page (`/roadmap`) every release (Andy,
   13 December 2026): move anything this release ships off it and onto
   `/releases`, and bring the rest up to date. Run `npm test` and `python3 -m unittest scripts.test_closure`,
   then open a PR to `main` and wait for its checks, which run on
   GitHub-hosted runners (the self-hosted runner VM was retired on
   21 December 2026, so there is nothing to switch on). Merging it deploys through Cloudflare Workers Builds
   (`patched-im-website`). After the deploy, run `npm run indexnow`.
11. **Check it is live:**
    - `https://github.com/birdseeed/patched/releases/latest` points at `vX`.
    - The "Check release against source" workflow on `birdseeed/patched` is green
      for `vX`. It starts by itself when the release is published. If GitHub had
      no Mac free it says cancelled, and tries again every six hours. If GitHub
      doesn't have the Xcode in `packaging/xcode-version.txt` yet, the files
      differ; it passes once GitHub adds that Xcode.
    - The raw `catalogue/catalogue.json`, `catalogue/security-fixes.json`,
      `catalogue/github-apps.json`, `catalogue/install-catalogue.json` and their `.sig` files on the public
      `main` match the signed copies, and `catalogue/icons/` is there too.
    - `brew info --cask birdseeed/patched/patched` shows `X`.
    - `https://patched.im` shows `X`, and `https://patched.im/download` redirects
      to the `vX` disk image and returns 200.
12. **Post on LinkedIn.** Post a release announcement on the Patched LinkedIn
    company page (as the page, not a personal profile): what changed in plain
    words, and a link to `https://patched.im/releases`. Same rule as the
    release notes: no references to older versions. If the release changes
    what Patched is or does, update the page's tagline and About too.
13. **Check everything else that's public** (Andy, 26 December 2026: every
    release). News on patched.im, the privacy page, the business and comparison
    pages, the screenshots, and the GitHub repository's description and README
    can all go out of date. Step 5d in the website's `AGENTS.md` has the list.
    Prepare these changes with step 10, so they go live together.
14. **Check the feature table** (Andy, 26 December 2026: every release). Go
    through the feature table on patched.im row by row against what this release
    ships: add a row for each new feature, correct rows that changed, and remove
    anything Patched no longer does. List only what is in the released build.
    Prepare this with step 10 too.

## Flagging a security fix

Patched waits before Update All and automatic updates install a new version of
an app (Settings › Updates › "Wait before installing new versions", 1 day by
default; organisations set `AppUpdateWaitDays`). A release listed in
`catalogue/security-fixes.json` skips that wait, as does one the developer
marks `sparkle:criticalUpdate` in their feed. Only list a release once its fix
is confirmed (the developer's security notes or a CVE), not on a hunch.

1. Add an entry to `fixes`: `bundleID`, `fixedIn` (the first version with the
   fix, as the app shows it) and a `note` naming the CVE or advisory. Updates
   to `fixedIn` or later, from a version below it, then install without
   waiting.
2. Bump `serial` (and `expires` if it is close), run
   `/bin/bash scripts/sign-catalogue.sh`, then `./scripts/verify.sh`.
3. Merge to `main` here, then copy `catalogue/security-fixes.json` and its
   `.sig` to the public repository's `main` (no release needed). Copies of
   Patched pick it up within 3 hours.

Never add a `security` or similar key to `catalogue/catalogue.json`: its
decoder refuses unknown keys, so every released copy of Patched would reject
the whole catalogue.

## Adding an app released on GitHub

`catalogue/github-apps.json` lists apps whose updates are GitHub releases. No
release of Patched is needed to add one.

1. Download the latest release in the staging VM and check it: the bundle ID,
   that it is notarised, that it carries the same Team ID as earlier releases,
   and that `CFBundleShortVersionString` equals the release tag (without its
   "v"). An app that pins a Sparkle key needs its feed in `catalogue.json`
   instead: an unsigned GitHub download is refused.
2. Add `bundleID`, `repository` (`owner/name`) and a `note`. If the repository
   releases more than one product, add `assetPrefix`, the start of the right
   file's name.
3. Bump `serial`, sign, verify, merge, then copy `catalogue/github-apps.json`
   and its `.sig` to the public repository's `main`. Copies of Patched pick it
   up within a day.

A GitHub source must never go in `catalogue/catalogue.json`: released copies of
Patched that do not know the kind would reject the whole catalogue.

## Adding an app to the install catalogue

`catalogue/install-catalogue.json` lists the apps people can install from the
Catalogue screen. No release of Patched is needed to change it.

1. In the staging VM, run `scripts/record-install-catalogue.sh <folder> <cask>`.
   It reads the bundle ID, Team ID, signer's name, notarisation, version and icon
   from the real app. Use only what it prints: a first install is checked
   against that Team ID and nothing else. Check that the signer is the developer
   you expect.
   For an app that comes as an installer package, `installerTeamID` must equal
   `teamID`, `installerGatekeeper` must be `Notarized Developer ID`, and the
   entry gets `packageApp`, the app's name from `installPath`. If the package's
   Distribution has no `<bundle>` with the app's ID, add `packageID`, the
   `pkg-ref` that carries the app's version.
   The script says whether it does (`namesApp`) and lists the parts'
   identifiers and versions (`packageIDs`).
   Leave out a package whose app reports another version than the cask: step 3
   doesn't check packages for being offered the same update for ever.
2. Add the app, with `description` in English and Simplified Chinese (say if it
   needs an account or a licence), one of the categories the checks list, and
   the icon's SHA-256. Copy the icon to `catalogue/icons/<bundle ID>.png`.
   If `scripts/scan-internal.sh` takes a run of its pixels for an email
   address, save the icon again with other PNG row filters rather than add an
   exception.
3. In the VM, run `swift run update-installer-checks --install-catalogue
   catalogue/install-catalogue.json`. It installs every app in the list into a
   temporary folder with all of Patched's own checks. Name bundle IDs after the
   path to try only those. Packages are downloaded and checked, not installed,
   because that needs an administrator's password.
4. Bump `serial` (and `expires` if it is close), run
   `/bin/bash scripts/sign-catalogue.sh`, then `./scripts/verify.sh`.
5. Merge, then copy the file, its `.sig` and `catalogue/icons/` to the public
   repository's `main`, icons first. Copies of Patched pick it up within a day.

If a developer changes Team ID, installs of that app are refused until the list
is corrected. Record it again, and find out why before trusting the new one.
