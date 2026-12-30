# Patched threat model

This covers `patched update`, `rollback` and `recover` for apps the current
user can replace without admin rights, from zip and dmg downloads. `.pkg`
updates handed to Apple's Installer are on by default; replacing root-owned apps
is experimental and off by default. Both are described at the end.

## What is checked for every update

1. **The installed app is the identity pin.** It must be signed with a Team ID
   (ten capital letters or digits). Unsigned and ad-hoc apps are refused, because
   there is nothing to pin the update to.
2. **The download.** https only, including every redirect. It is streamed to a
   private folder, capped at 4 GiB, and must match the feed's length, SHA-256 and
   SHA-512 whenever the feed gives them.
3. **Sparkle EdDSA.** If the installed app has `SUPublicEDKey`, the update must
   carry an EdDSA signature that verifies over the downloaded bytes. Key rotation
   follows Sparkle's own rule: a signature that does not verify against the
   installed key is accepted only if the new app passes the code-signature check
   pinned to the installed Team ID and Gatekeeper (step 5), carries a different
   `SUPublicEDKey`, and the download verifies against that new key. The new key is
   trusted because of the Team ID pin, never on its own; a dropped key, another
   team or a key the download does not verify against is refused.
4. **Unpacking.** Only Apple's `ditto` and `hdiutil` are used, called by full
   path with no shell. Disk images are attached read-only, never shown in Finder,
   and a password prompt fails instead of waiting. For an update whose image shows a
   licence first, Patched verifies the image's checksum and opens a private copy
   without the licence page; a fresh install of such an app is refused, because
   nobody has met its licence yet. Unpacking needs free
   space in advance and is stopped if it grows past a size or file-count budget.
   When the download link names no format (no `.zip` or `.dmg`, as with some
   Homebrew casks), the update path without admin rights identifies it after the
   download and the checks above, from its contents: a zip header gives zip, a disk
   image trailer gives dmg, and anything else, installer packages included, is
   refused (`unsupported_format`). The format only chooses `ditto` or `hdiutil`;
   every check below still applies. The admin path and fresh installs still need a
   format named by the link.
5. **The new app.** Exactly one app with the same bundle ID, and no symlinks that
   point outside it. Its code signature must be valid (strict, every architecture,
   nested code, revocation checked) and signed by the installed app's Team ID.
   Gatekeeper must accept it as notarised Developer ID software. Its version must
   be the one the feed offered and strictly newer than the installed one.
6. **After the swap.** The installed app is checked again (signature, Team ID,
   bundle ID, version and Gatekeeper) before the update counts as done, and again
   before the previous backup is deleted.

Rollback uses the same signature and Gatekeeper rules, so a backup that is not
notarised is refused.

Rollback restores the app bundle only. The app's data (Application Support, its
container, preferences, caches) is never copied or restored, so data a newer version
migrated on first launch stays migrated, and the older version may not be able to read
it. The app, the CLI result and the README say so; Time Machine remains the way to
restore data.

**Finder information.** Some developers' disk images attach Finder information or a resource fork to files and folders in the app.
No signature covers those. Patched's own signature check accepts them, but `codesign --verify --strict` doesn't, so Patched removes just these
two attributes from its own unpacked copy before checking it, for updates and for Self Service installs. The checks themselves are unchanged.

## What the tool trusts

- TLS and the system's certificate store, for downloads.
- Apple's code signing, revocation and notarisation services, through the
  Security framework and `spctl`.
- The Team ID in the installed app's signature, as the publisher's identity.
- Sparkle EdDSA public keys shipped inside installed apps.
- The update feeds (Sparkle, Electron, Homebrew, GitHub releases), but only to say where to
  download from. Everything they say is checked against the above.
- Homebrew, when an app's own Sparkle or Electron feed is missing (404 or 410),
  unreadable or not https. Whoever breaks a feed can cause this, so it never applies
  to an app with `SUPublicEDKey`: Homebrew carries no EdDSA signature, and that app
  stays refused. For other apps the feed proves nothing about the developer that the
  Team ID and notarisation checks don't. Only a confirmed cask is used, never a
  guess, and never in place of a source named in a catalogue.
- The curated catalogue: per-app sources (Sparkle, Electron or a Homebrew cask), apps
  with no update of their own, and developer package routes. A baseline is compiled into
  Patched. At most once a day `catalogue/catalogue.json` and its `.sig` are fetched from
  `raw.githubusercontent.com` (256 KB cap, single anonymous GET each, no user data) and
  used only if the Ed25519 signature verifies against the release key built into Patched,
  over `patched-catalogue-v1\n` followed by the file's bytes (so a release signature and a
  catalogue signature can never stand in for each other); it has not expired; and its
  serial is not lower than the last accepted one (no replay of an older signed file).
  Decoding is strict (unknown keys, duplicates, non-https URLs, a package route outside
  `/Applications` or without a 10-character Team ID are refused). The cached copy is
  verified again on every read. An entry only locates a feed, cask or package: the Team
  ID, notarisation, the app's EdDSA key and a package's Distribution and installer
  signature are still enforced, so a wrong or hostile entry cannot install anything the
  app's own pins reject. The worst a hostile signed catalogue can do is point an app at a
  wrong but correctly signed source, or hide an app's updates as "updated elsewhere"; the
  user's `catalogue.json` overrides any entry.
- GitHub release records, for apps on the signed list `catalogue/github-apps.json` (the
  same key, expiry and serial rules as the catalogue, over a context of its own,
  `patched-github-apps-v1`) and for repositories the user names in `catalogue.json` (by hand, or with Add Update Source…,
  which accepts https addresses only and saves nothing until the source has answered). Each
  is a single anonymous GET to `api.github.com` (4 MB cap, no redirect to another host).
  The record must be a published release of exactly that repository, its tag a plain
  version, and the file one of that release's own under
  `https://github.com/<owner>/<name>/releases/download/`. The file's size, and its SHA-256
  digest when GitHub gives one, are enforced; they come from the same place as the file, so
  they catch a damaged or swapped download, not a hostile repository. That is what the
  installed app's Team ID, notarisation and the version checks are for: someone who takes
  over a repository cannot install anything the app's developer did not sign. A record is
  cached for up to a week and used only while GitHub refuses more anonymous requests, so
  for that long a withdrawn release could still be offered.
- Apple's public App Store lookup (https, size-capped, strictly parsed), only to
  report a newer version of a Mac App Store app. It sends those apps' bundle IDs to
  Apple and nobody else, and its answer can never install anything (`app_store_managed`).
- GitHub's latest-release record for this repository (https, 256 KB cap), to say
  that a newer Patched exists and where its signed zip is. It is untrusted metadata:
  only `tag_name`, `html_url`, `draft`, `prerelease` and each asset's `name` and
  `browser_download_url` are read (plus the `id` and `digest` of the zip and `.sig`, only as
  the content fingerprint for the automatic self-update's wait); the tag must be digits and dots, `html_url` must
  be exactly this repository's release page for that same tag, and drafts and
  prereleases are ignored. An asset counts only if it is named exactly
  `Patched-<version>.zip` or `Patched-<version>.zip.sig`, appears once, and its URL
  is exactly `https://github.com/birdseeed/patched/releases/download/<tag>/<name>`;
  otherwise the release stays notify-only. The request is a single anonymous GET
  with a plain `Patched/<version>` User-Agent and no user data. The result is shown
  as "Patched X is available"; a direct click on Download opens that validated page
  in the browser, and a direct, confirmed click on Update installs the release as
  described in "Patched updating itself" below. Nothing is downloaded, installed or
  opened automatically, unless the user (or an organisation) has turned on "Also update
  Patched itself" (with or without automatic app updates), in which case the daily run may install it as
  described there. Patched's own row is never part of Update All.
- Apple's public OS version feed, `https://gdmf.apple.com/v2/pmv` (https, 1 MiB cap,
  strictly parsed), only to say that a newer macOS exists. It is untrusted metadata:
  only `PublicAssetSets.macOS` is read, and in each entry only `ProductVersion`,
  `Build`, `PostingDate`, `ExpirationDate` (optional) and `SupportedDevices`. An entry with a
  missing or wrongly typed field is dropped, and a feed of the wrong shape is not used
  at all. Only entries whose `SupportedDevices` include this Mac's device ID
  (`hw.target`) count. The request is a single anonymous GET with a plain
  `Patched/<version>` User-Agent and no user data, redirects only within
  gdmf.apple.com, on the normal check schedule and on a plain `patched check`. Its answer can never download,
  install or run anything: the most it can do is show a wrong version. The row can open only System Settings ›
  Software Update and the fixed Apple pages built into Patched; nothing in the answer becomes a link.
- `/Library/Preferences/com.apple.SoftwareUpdate.plist`, read as a file (the file
  itself must not be a symlink; 1 MiB cap) for what Software Update itself last found. Only its macOS entries in
  `RecommendedUpdates` and `LastSuccessfulDate` are read. It is used on its own when
  Apple's feed cannot be reached or used, and like the feed it can only change what
  the macOS row says.
- Patched's own Ed25519 release key, for Patched's own updates only (below).

## Patched updating itself

Releases up to and including 0.1.6 are ad-hoc signed, with no Team ID to pin and
nothing for Gatekeeper to accept as notarised; from 0.1.7 releases are signed with a
Developer ID Application certificate and notarised. The rules in "What is checked
for every update" would refuse Patched itself, and still do (the normal installer
never touches Patched). Self-update is a separate path with two trust anchors:
Patched's own Ed25519 release key, always, and the release Team ID pinned in the
running app, when it has one.

**The release Team ID pin.** `scripts/build-app.sh` writes `RELEASE_TEAM_ID` into the
app's Info.plist as `PatchedReleaseTeamID` (empty when unset), where the app's code
signature covers it. Self-update reads the pin from the running app's own bundle
(`Bundle.main`), never from the download.

- Empty (ad-hoc and development builds, and every release up to 0.1.6): self-update
  relies on the release key alone, as before. This is how 0.1.6 accepts 0.1.7.
- Ten capital letters or digits (Developer ID releases, from 0.1.7): the new app must
  also satisfy, through the Security framework (strict, every architecture, nested
  code, revocation checked), the requirement `identifier "im.patched.app" and anchor
  apple generic and certificate leaf[subject.OU] = "<TEAM>" and certificate
  1[field.1.2.840.113635.100.6.2.6] exists and certificate
  leaf[field.1.2.840.113635.100.6.1.13] exists and notarized`, that is Apple's
  anchor, the Developer ID intermediate, a Developer ID Application leaf for exactly
  that team and a notarisation ticket, and its signing information must name the
  same team and identifier. Its own Info.plist must pin the same team, so a release
  cannot drop or change the pin. An ad-hoc, other-team, non-Developer-ID or
  unnotarised download is refused (`release_team_mismatch`) even when its zip carries
  a valid release signature, so from 0.1.7 the release key alone is no longer enough.
  A revoked certificate or notarisation is refused as revoked; when the revocation
  check cannot reach Apple (OCSP or network unavailable) the update is refused with
  a "check your connection and try again" message. The requirement string has one
  source, `ReleaseTeamPin.requirementTemplate`.
- Anything else (lower case, wrong length, quotes, not text): every self-update is
  refused (`cannot_pin_identity`) before anything is downloaded. A damaged pin is never
  treated as "no pin", and the Team ID is validated before it is put in the requirement,
  so nothing can be injected.

`scripts/release.sh` refuses a pin on an ad-hoc build (such an app could never accept
its own next update), and with `SIGNING_IDENTITY` requires `NOTARY_PROFILE` and
`RELEASE_TEAM_ID` (ten capital letters or digits), the built Info.plist to carry it,
`TeamIdentifier=` in `codesign -dv` of the built app (the certificate actually used,
even when the identity is given by hash) to equal it, and, after stapling and before
any zip or signature is written, `codesign --verify --strict --deep` against the same
requirement string, read from `SelfUpdate.swift`, so a certificate of the right team
that is not Developer ID Application (Apple Development, say) is refused. `build-app.sh` makes the same format, ad-hoc and
certificate checks.

**Signing.** `scripts/release.sh` signs the final zip bytes with the private key,
which lives only in the owner's login Keychain (generic password, service
`im.patched.release-signing`, account `ed25519`). The key goes from `security` straight
into the signer's stdin; it is never in an argument, a file or the log. The script
then verifies the `.sig` against the public key built into Patched
(`PatchedReleaseKey` in `Sources/UpdateInstaller/SelfUpdate.swift`) and refuses to
produce release files if the key is missing or the signature does not verify. The
packaging checks use a throwaway key in a throwaway keychain.

**The disk image.** Each release also has `Patched-<version>.dmg`, for first installs
and Homebrew. It holds the same stapled app as the zip, and the image itself is
signed with the Developer ID Application certificate, notarised and stapled;
`release.sh` checks the image's team and the app on it against the same requirement
before publishing. Self-update never uses it: it still requires the Ed25519-signed
zip and, when pinned, the release Team ID.

**When it runs.** From a click on Update beside "Patched X is available" (menu
or Updates screen) or on the self-update notification's Update… button, and then
only after a second click on the confirmation ("Update Patched to X? Patched will
quit and reopen."). The notification button only brings up that confirmation.
Update All, ordinary scheduled checks and the command line (including `--all`) have
no path to it. It is offered only in an installed `Patched.app` whose bundle ID is
`im.patched.app`, and only while nothing else is checking or installing.

The one other way in is opt-in: "Also update Patched itself", off by default, beside
"Install updates automatically" and independent of it (managed key `AutomaticSelfUpdatesEnabled`,
which fails closed like the others). When an organisation forces `AutomaticUpdatesEnabled` off,
or sets it to an invalid value, and does not manage `AutomaticSelfUpdatesEnabled`, this is off
and locked too, so a Mac they meant to keep from installing on its own still never does. With it
on, the daily automatic run at the chosen time, after any app updates (none when automatic app
updates are off), calls `installSelfUpdateAutomatically`, which goes through the same
`startSelfInstall` and the same `SelfUpdater` as the confirmed click: every check below
applies unchanged and nothing is added or relaxed. It runs only when nothing else is going
on (no check, install, roll back, recovery, Self Service install, open question, Apple
Installer window or queued Update All), for a release with its signed zip, and only once
this Mac has known about that exact release for at least 24 hours. That time is measured
locally: Patched records the version, a fingerprint of the release's content and its own
clock time when its release check first reports it, and never trusts a date from GitHub.
The fingerprint is each file's GitHub asset `id` for the zip and the `.sig`, plus the asset
`digest` when GitHub gives one. A release whose ids are missing or not plain integers, or
whose digest is present but not exactly `sha256:` and 64 lowercase hex digits, has no
fingerprint and is never installed automatically. The wait starts again for
any other version, for the same version with a different fingerprint (a file deleted and
uploaded again under the same name gets a new id), and after a check that finds no newer
release (a release pulled and published again waits the full 24 hours from its return, as
long as a check on this Mac saw it gone in between). A
check that fails, or a record Patched cannot read or validate, says nothing and changes nothing.
The install is bound to a fresh offer: the release lookup of the latest check (the one the
automatic run started from, at most a few hours old) must have answered, with that version and
fingerprint, so an offer kept on screen from an earlier lookup is never acted on. A
first sighting in the future (a clock set back) is kept, so the release stays waiting until
the clock passes that time plus 24 hours: setting the clock back after a release was first seen
never shortens the wait. Moving the clock forward does shorten it, as it would any wait timed
by the wall clock, and so does a clock that was behind when the release was first seen and is
then corrected. Because the
run is once a day, the real wait is between 24 and 48 hours. A release that the automatic
path has started once, whether it failed or installed but could not reopen Patched, is not
started automatically again (the version and fingerprint are kept locally); Update still
installs it, and a newer version or fingerprint is tried as usual. Stop during the run also
cancels that day's self-update. A failure leaves Patched as it was, opens nothing
(not even the release page for a release that needs admin rights), keeps the normal Update
offer and is written to the local history. A success is written to the history before
Patched quits and reopens. While the setting is on, the "Patched … is available" notification (whose button
asks for a confirmed click) is not posted for a release the run will install; the reopened
Patched posts one "Patched was updated" notification instead, which has no buttons and only
opens the Updates view.

**What is checked, in order.** Any failure stops the update and leaves the
installed Patched exactly as it was:

1. The asset URLs are the exact GitHub release URLs above, and the release version
   is strictly newer than the running version.
2. The running bundle is a real, non-symlinked `Patched.app` that the user can
   replace (owned by the user, writable, folder writable, no immutable flags, not
   App Translocated). Otherwise it is refused as needing admin rights and the
   release page is opened instead.
3. Download, https only. The first URL and every redirect must be on
   `github.com`, `release-assets.githubusercontent.com` (where GitHub redirected
   release assets on 9 November 2026) or `objects.githubusercontent.com` (where it
   redirected them before). The zip is capped at 64 MiB and the signature at 1 KB,
   both streamed into a private 0700 folder beside the app.
4. The Ed25519 signature over the zip bytes must verify against the key built into
   Patched. A missing, malformed or wrong signature, a wrong key or a changed zip is
   refused before anything is unpacked.
5. The zip is unpacked with `ditto` under a small disk budget, and exactly one
   `.app` with bundle ID `im.patched.app`, with no symlink leaving it, is chosen.
6. The staged app's `CFBundleShortVersionString` must equal the release version
   exactly and be strictly newer than the running and installed versions, so an
   older, genuinely signed zip cannot be replayed under a newer tag.
7. `codesign --verify --strict --deep` with the requirement `identifier
   "im.patched.app"` must pass. When the running app pins a release Team ID, the
   Developer ID requirement above (which includes notarisation) must pass too, and
   the new app must pin the same team; with no pin there is no Team ID check, and
   the release signature is what vouches for the build. There is no `spctl`
   Gatekeeper assessment on this path.
8. Any quarantine flag is removed from the staged app (it has already been
   verified), so macOS opens the new build.
9. One atomic `renamex_np` swap with the running bundle. The installed app is
   checked again (identity, bundle ID, version, codesign and, when pinned, the
   Developer ID team); if that fails, the old app is swapped back. The previous version is moved to
   `~/Library/Application Support/Patched/Updater/backups/im.patched.app` and kept
   until the next self-update.
10. The new Patched is opened with `/usr/bin/open -n` and waits (at most 15 seconds)
    for the old process to exit before it touches any state; the old one then quits.
    If it cannot be opened, Patched says the update is installed and keeps running.

There is no journal for this path: before the swap nothing is changed, the swap is a
single rename, and after it the worst case is the previous version left in a hidden
`.patched-self-update-*` folder beside the app.

**What a stolen key or GitHub account means.** For an unpinned Patched (0.1.6 and
earlier) the release key is the whole trust anchor. Someone with the private key and
a way to serve a newer release (the GitHub account, or the repository) can make every
such copy of Patched that clicks Update install their code as the user, with the
user's rights. A pinned Patched (0.1.7 and later) also needs the code to be signed
with the owner's Developer ID Application certificate, so the attacker needs that
certificate's private key (or Apple to issue one for the team) as well as the release key. That is the same as the
compromise of any vendor's signing key, which this tool already accepts for other
apps. A GitHub account compromise alone is not enough: without the key, a
replaced zip fails the signature check, and the attacker can only withhold
releases, offer an old version (refused as not newer), or point the release page
somewhere (Download opens only the exact release page URL). If the key is lost or
leaked, the only fix is a release with a new key built in, installed by hand.

With "Also update Patched itself" on, the same compromise reaches those users without
anyone clicking Update: a malicious release that passes every check (a signature with the
release key, and for a pinned Patched the owner's Developer ID and notarisation) is
installed at the next daily run once its 24 hours are up. The mitigations: it is off by
default (and an organisation that turns automatic updates off turns it off unless it says
otherwise); it uses exactly the same checks as the
click, so it needs exactly the same keys; the 24-hour wait, counted on each Mac from when
that Mac first saw the release, gives time to notice and pull a bad release (and Apple to
revoke its certificate or notarisation, which the revocation check then refuses) before
anyone receives it automatically, and swapping the files of a waiting release starts that
wait again; and an organisation can force it off with
`AutomaticSelfUpdatesEnabled` (or `AutomaticUpdatesEnabled`) set to false. A GitHub
account compromise alone still gains nothing: without the keys a replaced zip fails the
same signature check. The wait is best-effort, not a security boundary. It relies on what
GitHub reports: the asset ids and digests come from the same untrusted release record, and
the download is still fetched by name, so it is not pinned to the id that waited (the
signature check is what protects the content). A release pulled and published again while
no check on this Mac saw it gone (the Mac was asleep, offline or Patched was not running)
keeps its first sighting, and a clock moved forward shortens the wait.
TLS to GitHub is relied on only for availability, not for integrity.

**Later.** A full Gatekeeper (`spctl`) assessment of the new app on this path, as the
normal installer does for every other app (the requirement already demands a
notarisation ticket).

## Automatic updates

Off by default, set by the user in Settings or by an organisation through managed preferences
(`AutomaticUpdatesEnabled`, `AutomaticUpdatesTime`, `AutomaticSelfUpdatesEnabled`, `OpenAppDeferrals` and
`OpenAppCountdownMinutes`, for `im.patched.app`). It is the one
deliberate exception to "nothing installs until you choose Update". The only code that can
start it is the scheduler's `runAutomaticIfDue`, after a successful check, when the setting
(or "Also update Patched itself") is on, the chosen time has passed by no more than 6 hours and it is still the same day (the window never crosses midnight, so a late time has a shorter window), and no run is recorded for today.
It calls the same `updateAll` as the Update All button, in a narrower `automatic` form, so
every check in "What is checked for every update" applies, and each app is rechecked just
before its install. With only "Also update Patched itself" on, `updateAll` is not called at
all: the run installs no app and goes straight to Patched's own update.

Exclusions, enforced twice (in Update All's selection and again in the automatic form):
installer packages (Apple's Installer needs a password), root-owned or admin apps, including
those with a developer package route (consent is never passed), Patched itself (it is never one of the run's apps; the separate opt-in "Also update Patched itself" uses the self-update path, see "Patched updating itself"), hidden apps and
Mac App Store apps (the App Store is not even opened). Open apps are skipped, and the run never
quits an app unless the user or their organisation turn on enforced updates (see "Enforced updates for open apps"
below), and it never force quits. Recovery never runs. It waits while an install, roll back or recovery is running, and is
skipped after a check that mostly failed offline. It does not wake the Mac or hold power
assertions. Roll back works as for any update.

Managed values are read with `CFPreferencesAppValueIsForced`: only a forced value counts, so a
user default is never mistaken for policy. A forced value locks the control. A forced
`AutomaticUpdatesEnabled` or `AutomaticSelfUpdatesEnabled` of the wrong type fails closed (off and locked, reported in Settings),
and a forced `AutomaticUpdatesEnabled` of false, or an invalid one, also turns off and locks an unmanaged
`AutomaticSelfUpdatesEnabled`, so a bad profile cannot leave installs running that the organisation meant to stop. A time that
is not exactly `HH:mm` is ignored and reported, and the user's time or 02:00 applies. It waits
while installing is blocked or a confirmation is open, and it does not dismiss one. An attacker who can write managed preferences already
runs as root or controls the Mac's MDM, and gains nothing here that they could not do
directly.

### Waiting before new app versions

Update All and the automatic run leave a new version of an app alone until this Mac has known about that exact
offer (path, version and build) for `AppUpdateWaitDays` days, 1 by default, 0 to 30 when managed. The first sighting
is this Mac's own clock at the check that found it; no date from a feed is trusted. A sighting in the future (a clock
set back) restarts the wait from now rather than holding the update for ever; moving the clock forward shortens it,
as with any clock-timed wait. Each app is rechecked just before its install, and a version that is newer than the
one that waited starts its own wait, so a release published minutes before a run is never installed by it. An
invalid managed value keeps the default wait, locked. The wait never applies to a click on one app (Update Now).

Two signals skip the wait. `sparkle:criticalUpdate` comes from the developer's own feed, which Patched already
trusts to say what to install (its downloads still pass every check, including the app's pinned EdDSA key); a
hostile feed could mark a release critical, but it could equally have served that release at any time before this
setting existed. The security fix list (`catalogue/security-fixes.json`) is trusted like the curated catalogue: an
Ed25519 signature with the release key over a context of its own (`patched-security-fixes-v1`), so it cannot pass as
a catalogue or release signature or the other way round, an expiry date, and a serial that never goes down. It can
only shorten a wait for an app and version it names; it never chooses what is installed or from where. Release notes
are never read for keywords.

### Release notes

What's New shows text written by whoever controls a feed, a GitHub release or an App Store listing. It is never
rendered as a web page: there is no web view and no HTML importer. `ReleaseNotesDocument` reduces HTML, Markdown or
plain text to blocks of plain text in time proportional to its length. Scripts, styles, images and link addresses are
dropped, and so are control characters, zero-width characters and the ones that reverse the direction of text. At
most 64 KB is kept from a check, 512 KB is read from a page, and 20,000 characters are shown. The view uses verbatim
text, so nothing in the notes can be clicked. The sheet says who wrote them.

Notes that live on a page of their own (Sparkle's `releaseNotesLink`, or the GitHub release a download belongs to) are
fetched only on a click on What's New: an https GET with no cookies and no identifying data, with redirects held to https, or
to `api.github.com` for GitHub. The server learns that someone at this address read the notes, which its download
would tell it too. Open in Browser opens only an https address, on a click. A hostile feed can write misleading words;
it cannot make a release eligible, change what is installed or skip the wait, because notes are kept apart from every
field that decides those.

### Skipped versions

Skip Version leaves one exact offer (version and build) of one app alone until its source offers anything else. It is
the user's own choice, kept in their own preferences, and it can only stop an install: skipping, or a tampered list
of skips, never causes one. It does hold back a security fix if that is the version skipped, so the row says when the
version is marked critical or is on the signed security fix list. An organisation that enforces updates can set
`AllowSkippingVersions` to `false`: Skip Version goes, and earlier skips stop applying. A roll back skips the version
it removed.

### Holding and pinning apps

An organisation can stop updates to a named app with the forced managed preference `AppPolicies`. A user default is
never read as policy. A policy can only stop an install: it chooses no source or version and skips no check. The
installer itself refuses a held update, after the app and the command line have already left it out, and the policies
are read again just before each install. An entry with a readable bundle ID and anything else wrong is read as a hold,
and a list that cannot be read pauses automatic runs, because the risky outcome here is installing what the
organisation meant to stop. A hold also keeps an app on a version with a known security problem; the guide says so and
the status report counts it. It does not stop an app's own updater or the App Store, and a user who can replace the app
can still do so by hand.

### The status report

With the forced managed preference `StatusReport` set to true, Patched writes one JSON file (mode 0600) in the user's
own Application Support folder: counts, times, and the name, bundle ID and versions of apps with an update outstanding.
Not the full list of installed apps, and no paths. Patched never sends it, and Settings tells the user it exists. Any
other value of the key writes nothing and removes the file. The user can edit or delete it, so it is no evidence against
someone who controls the account. Patched reads back only the first-outstanding and last-check times, never anything
that affects an install. The sample MDM script runs as root over a file the user controls: it skips links, special and
oversized files, and passes on only text that matches a plain number or a date.

### Enforced updates for open apps

Off by default, only while automatic updates are on, set by the user ("Make open apps update" in Settings) or by
`OpenAppDeferrals` (0 to 10, 0 is off) and `OpenAppCountdownMinutes` (1 to 60). With it on, an app the automatic run
skipped because it was open is asked about afterwards in Patched's own window, with Update Now and Not Now. Each Not
Now uses one deferral of that one update (keyed by path, version and build, so a newer version starts a fresh count;
the counts are kept locally with the other automatic-update state). With none left, a final countdown runs and at
zero Patched quits, updates and reopens the app through the same `quitAndUpdate` path as a confirmed click.

- **What a malicious catalogue or feed can now cause.** Nothing new is installed: the question covers only what the
  automatic run would install anyway (standard privilege, signed .app swaps that pass every check in "What is checked
  for every update"), never installer packages, admin apps, App Store apps, hidden apps or Patched itself, and only the
  exact offer the user was asked about is installed. What a hostile feed gains is the ability to make Patched ask, at
  most once a day per update, for a polite quit of an app the user already has, and, after the deferrals run out, to
  quit it after a visible countdown. A feed that keeps publishing new versions only restarts the count, so it delays
  the countdown rather than hastening it. Before enforcement this needed a user's click.
- **Countdown spoofing.** None from Patched's side: the question is Patched's own window, not a notification or a web
  page, and no feed text appears in it beyond the app's name as installed on the Mac. Another app could draw a window
  that looks like it, but it gains no power from Patched by doing so.
- **Data loss.** The quit is the polite `NSRunningApplication.terminate()` that a confirmed Update already uses; Patched
  never force quits or sends a signal. An app that asks about unsaved work and does not quit within the existing
  timeout is left running and recorded as "Couldn't quit, app is waiting for you", and it is tried again at the next
  daily run with no deferral refunded. The countdown and the question only run while someone is at the Mac (screen
  unlocked, awake, recent input): it pauses while locked or asleep, so nobody comes back to find work closed unseen.
- **Fail safe.** An invalid managed value (wrong type, a number that isn't a whole number, or out of range) turns enforcement off and locks it,
  the opposite direction from the restrictive keys, because here the risky outcome is quitting apps. Turning it off,
  or turning automatic updates off, ends a countdown in progress without quitting anything.

## Self Service

An organisation can give people a catalogue of approved apps that they install for
themselves. The catalogue is the managed preference `SelfServiceCatalogue` for
`im.patched.app`, read with `CFPreferencesAppValueIsForced` like the automatic-updates keys:
only a forced value counts, so a user cannot supply or extend a catalogue. The "Available"
screen that lists it is coming in the same release; the installer, recovery and
`patched catalogue list` are in place now.

**What is trusted.** MDM is trusted to deliver the catalogue: whoever controls the
configuration profile decides which apps can be installed and which developer each one is
pinned to. An attacker who can write forced managed preferences already runs as root or
controls the Mac's MDM. The trust anchor for a fresh install is the **Team ID pinned in the
catalogue entry**: with no app installed there is nothing else to compare against, so a
download signed by any other team is refused, however it was served.

**Without a `BundleID` the Team ID is the whole anchor.** An entry that omits `BundleID`
accepts any app that its developer has signed and notarised, not only the app the
administrator meant: a large developer ships many apps under one Team ID. `BundleID` is the
normal case and is strongly recommended; `patched catalogue list` warns about every entry
without one.

**The feed chooses the build.** The update source (Sparkle feed or Homebrew cask) decides
which download is offered, and Patched only checks that the download is the version the feed
names. A feed, or whoever controls it, can therefore offer any build that team has signed and
notarised, including an older one with known flaws: with nothing installed there is no
"must be newer" rule. A possible later hardening is an optional `MinVersion` per entry that
refuses anything older; it is not in version one.

**Parsing.** Strict and per entry, with no network. At most 500 entries (more makes the whole
catalogue invalid) and bounded string lengths. Every key must be known, so a misspelt key such
as `BundleId` cannot silently drop a check. `TeamID` must be ten capital letters or digits.
Exactly one source: an https `SparkleFeedURL` with a host and no user name or password, or a
`HomebrewCask` token in Homebrew's character set. A value of the wrong type or form makes that
entry invalid, with a plain reason, and the others still work. A top-level value that is not an
array makes the whole catalogue invalid. The feed is looked up only when the user chooses
Install for that entry.

**Where it installs.** `~/Applications` only, so no admin rights and no privileged code are
involved. The folder is created (mode 0700) if it is missing; a symlink anywhere in its path, a
folder owned by someone else, or one the user cannot write is refused. Entries marked
`NeedsAdmin` are shown and never installed. Anything already at the destination is never
overwritten: the move into place is `renamex_np` with `RENAME_EXCL`, so an app that appears at
the last moment still wins, and the user is pointed to Updates.

**The checks.** A fresh install is the update pipeline with no app to replace:

- Applied as for updates: https-only download and redirects, the 4 GiB cap, length, SHA-256 and
  SHA-512 when the feed gives them, the unpack budget, `ditto` and `hdiutil` with the same
  options, exactly one matching app in the download, no symlinks leaving the bundle, a strict
  code signature pinned to the entry's Team ID, Gatekeeper's notarised Developer ID assessment,
  the version the feed offered (unless Homebrew's SHA-256 names the exact file: some developers label the
  app differently from the release, and the digest already rules out an older copy), the per-app lock, refusal while a journal is unreadable or
  unfinished, and verification again after the move (signature, Team ID, bundle ID, version and
  Gatekeeper). Only zip and dmg; installer packages are refused.
- Compared with the catalogue entry instead of the installed app: the Team ID, and the bundle ID
  when the entry gives one. Without a bundle ID the download must hold exactly one app.
- Not applicable: "strictly newer than the installed one" (nothing is installed), the Sparkle
  EdDSA check (the public key would come from the same download it is meant to check, so it
  adds nothing over the Team ID pin), the App Store receipt check and backups (there is no old
  app). Quarantine is handled as for updates: Patched neither adds nor removes it.

**Journal and Recover.** A fresh install writes a `freshInstall` journal before every step, and
the existing `recover` (at launch, from Recover, and `patched recover`) finishes or undoes it:

- Interrupted before the move (`staging`, or `prepared` with nothing of ours at the
  destination): the staging folder and download are removed; the destination is not touched.
- Interrupted after the move but before success was recorded (`prepared` or `swapped`), with
  the very folder the journal recorded (same device and inode) at the destination: it is
  checked again (signature, Team ID, bundle ID, version and Gatekeeper). If that passes, the
  install is finished and the app kept. Otherwise it is removed, but only if it still has the
  journal's bundle ID and nothing runs from it. Anything else at the destination is left alone
  and reported.
- Once a fresh install is finished or undone and cleaned up, its journal is deleted rather
  than kept: there is no backup to roll back to, and an older Patched that does not know the
  `freshInstall` kind would otherwise pause all updates over a journal it cannot read.
- A fresh-install journal names the folder it was started in. Recovery refuses one whose
  target is not directly in that folder, or whose folder is neither this user's
  `~/Applications` nor `/Applications` (used by the app catalogue, below), so an edited
  journal cannot point recovery at an app anywhere else.
- Until the app in the download is identified, the journal carries a placeholder bundle ID
  whose lock the running install holds, so a concurrent `recover` leaves a live install alone.
- Finished: nothing to undo.

A copy that fails the check after the move is removed in the same way during the install
itself. If it cannot be removed (for example it is already running), Patched never quits or
kills it: the journal stays open and the result says that the copy at that path is unverified,
not trusted and should be deleted. An older Patched cannot read a
`freshInstall` journal; it reports it as unreadable and refuses updates until it is resolved,
which fails safe.

## App catalogue

The Catalogue screen offers well-known apps from Patched's own list, `catalogue/install-catalogue.json`. It uses the
Self Service pipeline above, with these differences.

**What is trusted.** The list, because it says which developer an app must come from. It is signed with the release key
over a context of its own, `patched-install-catalogue-v1`, so no other signed file can stand in for it, and it follows the
catalogue's rules on expiry, serial and strict decoding (256 KB cap, 500 apps, unknown keys refused, verified again on every
read). Unlike the update catalogue, a hostile signed list could do real harm: it could pin an app's name to another
developer's notarised app. So each Team ID and bundle ID is read from the real app by `scripts/record-install-catalogue.sh`
and compared with the developer's name on the certificate, never typed from memory. Every entry must have both.

**What is not trusted.** Homebrew, the developer's feed and GitHub only say where to download from, as for updates. Whoever
controls one can offer an older build signed by the same developer, as in Self Service.

**Icons and descriptions** come from the same place as the list. An icon must match the SHA-256 in the signed list (128 KB
cap) before it is decoded, so nobody but the holder of the release key chooses a picture Patched opens.

**Privacy.** Nothing is requested until the screen is shown or, with the catalogue on and no organisation's
list in its place, until the app updates another app from an
installer package through its helper, which may need the list. Then: the list and its signature at most once a day, and each
icon once (icons only for the screen). GitHub can see that an address asked for an icon, not who asked. Which apps are already installed is worked out on
the Mac and never sent.

**Where it installs.** `/Applications`, when the user can write there, and otherwise `~/Applications`. No admin rights are used
or asked for, except for an app that comes as a package (see "New apps from a package"). `/Applications` may belong to root; every other rule on the folder still applies, and nothing already there is
overwritten. Recovery accepts a fresh-install journal for those two folders only.

**Organisations.** A forced `SelfServiceCatalogue`, even one that can't be read, always replaces this list: the two are never
mixed. `InstallCatalogueEnabled` switches the list on or off and locks the setting; a value of the wrong type switches it off.
Without that key it starts switched off on a Mac where an organisation installed Patched. This is a choice about what Patched
offers, not a control on what people can install by other means.

## macOS updates

Patched shows when a macOS update is available and can remind you about it. It never
downloads or installs macOS, never runs `softwareupdate` and never asks for admin rights
for this. The install action is opening System Settings › Software Update, where Apple's
own updater asks for your password and does the install. Update All, automatic updates
and the command line's `update` leave the macOS row out, and this exclusion is enforced
in the same places as the `.pkg`, admin and App Store exclusions.

It reads two sources, both Apple's (see "What the tool trusts"):
- `https://gdmf.apple.com/v2/pmv`, Apple's public list of macOS versions. Patched makes one
  anonymous GET on the normal check schedule and on a plain `patched check`. The response is size-capped and strictly
  parsed, and only versions whose supported-device list includes this Mac count. It is
  untrusted metadata: the worst a wrong or hostile answer can do is show a wrong version
  or a needless reminder, because the row can open only System Settings and the fixed Apple
  pages described below.
- `/Library/Preferences/com.apple.SoftwareUpdate.plist`, which is readable without admin
  rights, for what Software Update itself has found. This needs no network. When Apple's
  feed cannot be reached or parsed, or does not list this Mac, the plist's answer is shown
  on its own.

A newer version of the running major is an update. A newer major is shown as available,
for information only.

The row also links to Apple's What's New page for that macOS version and to Apple's security
releases list: fixed `support.apple.com` URLs built into Patched, opened in the browser only
on a click, with nothing fetched from them and nothing parsed.

Deadlines set by an organisation will come in a later release. They will be read only
from forced managed preferences, as automatic updates are, and fail closed (no deadline)
on a value of the wrong type. They will never block the Mac or quit apps.

## Update history

Patched keeps a record of each update run in `~/Library/Application Support/Patched/history.json`:
when it ran, what started it (the schedule, Update All, one app's Update, or `patched update`), how
many apps were checked and had updates, and for each app attempted its name, bundle ID, old and new
versions, the result, the same plain-English line the Updates screen showed, and a short refusal
code. A scheduled run that found nothing, or had to wait, is recorded too. `patched update
--dry-run` records nothing.

- **It never leaves the Mac.** Nothing in the history is sent anywhere: no network request reads
  it, and the only requests Patched makes are the ones listed under "What the tool trusts". The
  history is read only by the History screen, its Export CSV… button and the one "Last run"
  line in the menu.
- **It is a record, not an input.** Nothing reads the history to decide what to check, install,
  roll back or announce. Someone who can change the file can only change what History shows.
- **Written safely.** The app and the command line both write it, so each change takes a lock on
  `.history.lock` beside it, re-reads the file, and replaces it atomically (a 0600 temporary
  file, fsync, rename). A file that is not a regular file owned by you, is larger than 16 MB, or
  cannot be decoded is never parsed in part or overwritten: it is moved aside as
  `history.json.unreadable-<time>` and a new history starts. A history written by a newer
  Patched (a higher `version`) is left exactly as it is, and nothing is recorded into it. A
  writer waits at most a second for the lock, then records nothing. A history that cannot be
  read or written never stops or changes an update.
- **Only real attempts.** An app is listed only when an install was actually attempted. On the
  command line, refusals before that (a filename-only match, a Mac App Store app, a check that
  failed) are reported as before but not recorded as failed updates. Apps whose check failed
  are not counted as up to date.
- **Kept for 90 days or the last 500 runs**, whichever is smaller, pruned when the app opens and after
  each `patched update` run.
  Each run is capped at 300 apps and each line in length, so the file stays small.
- **Export only on a click.** Export CSV… writes a copy only after you choose a file in the
  save panel, and only there. Any cell a spreadsheet would read as a formula (starting with
  `=`, `+`, `-`, `@`, a tab or a carriage return, even after leading spaces) is prefixed with an apostrophe, so an app
  name or message cannot run as one when the file is opened.
- **Local privacy.** The file holds app names, versions and messages that can include folder
  paths, readable by your account like the update journals. Uninstall removes it with the rest
  of the Patched folder. Under `PATCHED_FORBID_REAL_STATE=1` the default store keeps to memory.

## Out of scope

- **Malware already running as you.** It can change your apps directly, so the
  tool does not try to defend against it, beyond cheap checks: it refuses to
  delete through symlinks or outside its own folders, and checks again just before
  the swap.
- **A developer's own signing key or update server being compromised.** An update
  signed and notarised under the right Team ID is accepted.
- **A Patched release that was not built from the public source.** Patched does not
  check this when it updates itself. `scripts/check-release.sh` and the public
  workflow that runs it on each release do, after it is published, so a mismatch is
  visible to anyone but does not stop an update.
- **Root, admin-owned apps and `.pkg` installers.** Refused (`needs_admin`,
  `unsupported_format`) unless the admin path below can take them: installer packages
  (on by default), a developer package route for a root-owned app (see "Developer
  packages for root-owned apps"), or the experimental replacement.

## When something goes wrong

- **Fail closed.** Any check that cannot pass refuses the update with a reason.
  The installed app is left untouched and temporary files are removed. One outcome
  is reported as an update although Patched installed nothing: `updated_itself`, when the
  app replaced itself (Sparkle's "install on quit", for example) while Patched was preparing
  the same update, up to the moment Patched would swap. Patched then reopens that copy and
  calls the app updated only if it has the same bundle ID, passes the strict signature check
  for the pinned Team ID and Apple's notarisation assessment, and is strictly newer than the
  version Patched prepared against (by exact numeric comparison). That check does not cover
  the feed's Sparkle EdDSA signature, the offered version or the download checks, because
  Patched did not download that copy: it vouches only that the app's own developer signed
  something newer. Anything else at the path is refused as before. Rollbacks never report it.
- **One-step swap.** The new app replaces the old one in a single atomic
  exchange. If the new app fails its checks afterwards, the old app is checked and
  put back.
- **Backups.** The old version is kept in
  `~/Library/Application Support/Patched/Updater/backups` until the next update, or
  for less if the user chooses "Keep backups" for 30 days, 7 days or "Don't keep"
  (Settings > Updates). The default deletes nothing extra. Deleting extra backups
  (that setting or Delete Backups…) goes only through `FileSafety.removeTree`
  within the backups folder, on folders directly under `backups/<bundle ID>/`; a
  symlinked app folder is refused. Nothing is deleted while any journal cannot be read
  or is not `finished` or `reverted`, and a folder a journal still names (`backupDir`,
  `restoredFrom`) is kept unless that journal is `finished`. An app another Patched
  run holds (its lock) is skipped, hidden `.partial-*` and `.superseded-*` entries
  are never removed on their own, and an app's folder goes once it is empty.
  Patched's own previous version (`backups/im.patched.app/previous-*`, which has no
  journal and is never restored by Patched, only by hand) follows the same rules,
  aged by its folder's modification time.
  `rollback` puts it back the same way. A same-version backup is set aside while an
  update is prepared and put back if the swap does not happen (also by `recover`).
- **Journal.** A journal written before every step lets `recover` finish or undo
  an interrupted update. When it cannot prove which state is safe, it changes and
  deletes nothing, leaves the app stopped, and says so.
- **Running apps.** Updates, rollbacks and `recover` refuse to touch an app that is
  running from an affected bundle. An app is only quit if you ask (`--quit`). It is asked to
  quit, never force-killed, and is only relaunched from a bundle that has been verified:
  the new app after a verified update, the old app when it still verifies as the old app
  (signature, Team ID, bundle ID and version) after a refusal, or a copy the app installed
  itself that passed the `updated_itself` checks above. If none of these holds, the app is
  left closed. The check looks at more than the app's own instances: it also lists every
  process on the Mac whose executable lives inside the bundle (login items in
  `Contents/Library/LoginItems`, XPC services, and tools in `Contents/MacOS` however
  they were launched, symlinks included), using `proc_listallpids` and `proc_pidpath`.
  The bundle path is compared with a trailing "/", so `Foo.app` never matches
  `Foo.app2`. Each such process is put in one of three classes, and nothing is ever
  killed or signalled. An *ignorable* process (anything inside an app extension, a
  `.appex`, such as a widget; or a crash reporter named `crashpad_handler` or
  `chrome_crashpad_handler`) never blocks a zip or dmg swap: macOS relaunches extensions
  from the new bundle and crash reporters hold nothing. It is not asked to quit either.
  A *quittable* process is the main executable of a nested `.app` (a login item or a sync
  service). With `--quit` (or the Updates screen's quit consent) it is asked to quit
  politely, exactly like the app (`NSRunningApplication.terminate`, never a force
  terminate), waited for up to the quit timeout, and the bundle is looked at again; without
  that consent it blocks. A nested app that Patched itself quit is reopened afterwards,
  from the new bundle once the update is verified. After a refusal or failure before the swap it
  is reopened only from a bundle at the same path that can be vouched for, by the rule that
  governs the app itself: the unchanged old app (it still verifies against the transaction's
  journal), or a verified newer copy the app installed itself (reported as `updated_itself`).
  Anything else at the path, and any case without a journal, leaves the nested app closed.
  On the admin route Patched does not reopen nested apps it quit at all; it reopens only the
  app itself, under the same rule.
  Nothing Patched did not quit is ever reopened. Every *other* process (XPC services, daemons, bare tools,
  Sparkle's updater, anything inside a framework) blocks, even with `--quit`: the update is
  refused with `helper_running`, naming it and its pid, and you quit it yourself. The one narrow exception to the quit-then-refuse order: a blocking helper that another app outside the bundle started (its parent is known, is not launchd and is not inside the bundle, such as Chrome's extension host inside Claude) outlives the app, so before anything is asked to quit the update is refused with `held_by_other_app`, naming the holding app, and nothing is quit or reopened. Rollback
  and recovery treat ignorable processes the same way; recovery never asks a nested app to
  quit, and rollback does so only under the same consent it needs to quit the app. The sweep
  runs before the download (nested apps are not yet asked to quit), again before the app is
  quit, once more after the quit (helpers get up to 10 seconds to follow the app out) and a
  last time immediately before the swap, all with the same classification. It is
  best-effort: it sees only processes the current user may inspect.
- **Helpers and `.pkg` updates.** `.pkg` updates do not refuse on helpers running from inside
  the bundle (an updater daemon, a sync service), because Apple's Installer and the package's
  own scripts replace the app and manage its background processes. The app itself must still be
  quit: a running instance is refused with `app_running`, or asked to quit with `--quit`, as
  for any update. The zip and dmg swap, rollback and recovery keep the helper classes above.
- **Cancelling.** A single update can be cancelled from its row until the commit
  point (the quit and swap). Cancelling stops the download or unpacking and removes the
  download and staging folders, leaving the app and its backups as they were. After
  the commit point there is no Cancel, and a late one is ignored, so the swap and
  its verification always run to a verified result or a verified swap back.
- **Uninstall.** `patched uninstall` and the app's Uninstall Patched… delete only Patched's
  own files: its Application Support, Caches and Logs folders (and the older `mac-updater`
  ones), its state migration files, the optional check LaunchAgent (booted out first), its
  user defaults, empty `.patched-self-update-*` and `.mac-updater-*` staging folders, and
  last the app, which goes to the Bin. It plans first and plans again before deleting, and
  refuses, deleting nothing, while any journal is unfinished or has cleanup pending, while a
  migration is unfinished, while a staging folder holds an app or is named by a journal, while
  another copy of Patched is running, or when a folder it would delete is a symlink (symlinks
  are never followed, and nothing outside the Patched folders is touched). There is no force
  option; the way forward is `patched recover`. Backups are kept in place by default so a
  reinstalled Patched can still roll back; they are deleted only with `--delete-backups`
  or the Delete Backups button. Managed preferences are never read or changed, an app
  installed by Homebrew is left for `brew uninstall --cask patched`, and the login item can
  only be removed by the app itself or by the user in System Settings.

## Homebrew

Patched reads Homebrew's Caskroom to learn which apps it installed, and runs `brew` for three jobs: correcting
Homebrew's record after an update, dropping it after an uninstall, and the optional list of command-line packages.

- **Which `brew`.** Only `/opt/homebrew/bin/brew` or `/usr/local/bin/brew`, by fixed path and never from `PATH`. It must
  resolve to a file inside that prefix that the current user owns and that is not writable by everyone. Never as root.
  Homebrew's own code is trusted as far as the user who installed it already trusts it: it runs with their rights, and
  anything able to change it could already do whatever Patched can.
- **How.** An argument list, never a shell; tokens and package names must match Homebrew's own character set and can't
  start with a dash; a short fixed environment; one command at a time, each with a timeout. `SUDO_ASKPASS` is
  `/usr/bin/false`, so a step that wants an administrator fails instead of asking for a password.
- **The record is a hint.** A Caskroom entry can only choose which public cask describes the app. The Team ID,
  notarisation, version and digest checks on the download are the same as for any other source.
- **After an update.** `brew upgrade --cask` runs only when the cask is exactly the version Patched has just installed
  and verified. For an app that updates itself, Homebrew is first asked whether it thinks the app is out of date; if so
  nothing is run. Any other cask must hold one app, a SHA-256, and nothing but links, completions and quit rules: a
  package, script, launch job or dependency means it is left alone. The app is closed, and a copy of the verified bundle
  is kept beside it. Afterwards the bundle ID, versions, signature, Team ID and notarisation are checked again and a new
  quarantine mark counts as a difference. If anything is wrong the kept copy is swapped back.
- **If it is cut short** (power loss, force quit) while Homebrew is replacing the app, the verified copy stays in
  `.patched-homebrew-*` in the same folder and the previous version is in Patched's backups. Copies older than a day are
  removed by the next such update. `patched recover` doesn't know about them.
- **After an uninstall.** Once the app is in the Bin, `brew uninstall --cask --force` drops Homebrew's record of it, because
  `brew upgrade` could otherwise install it again. It runs only when the app is gone from its place, the cask holds no other
  app, and its recorded steps are links, completions and quit rules. For anything else, including a cask that would run a
  script or delete files, Patched runs nothing and shows the command.
- **Command-line packages** have no developer signature for Patched to check. Homebrew checks each download against the
  digest in its own list, and that is the only check. So the list is off by default, says this on the screen, runs only
  on a click, and is never part of Update All for apps, automatic updates or notifications.

## State migration

The current support and cache folders are `~/Library/Application Support/Patched/Updater`
and `~/Library/Caches/Patched/Updater`. First use migrates legacy `mac-updater` state
without overwriting existing destinations. An unfinished transaction keeps the
legacy folders selected and reports that `patched recover` must run first; the
selected catalogue and cache stay with that state until migration is safe. Existing
entries beside `Updater` remain untouched. A durable completion marker prevents
recreated legacy folders being merged automatically. After an interrupted rename,
recovery selects the moved support root and retains any unmoved cache until its
journals have been recovered. Quit the app before running recovery so its retained
migration lease can be released.

## Privileged helper

Added 13 December 2026 (PLAN.md Phase 4, built early at the owner's request). Its purpose is to
remove the "needs admin rights, open the app's own updater" dead end for apps owned by the system,
such as Google Drive, without a password prompt for every update. It is **opt-out**: Patched
registers it, macOS asks an administrator once to allow it, and from then on those apps update
like any other, including in Update All and automatic runs.

**What it is.** `Patched.app/Contents/MacOS/PatchedHelper`, a launch daemon registered with
`SMAppService.daemon(plistName: "im.patched.helper.plist")`. It runs as root, on demand only (one
Mach service, `im.patched.helper`; no `RunAtLoad`, no `KeepAlive`), and exits after a minute with
nothing to do, so launchd starts the copy inside the current Patched.app next time (after a
self-update too). It has no network client of its own beyond what the code signing and
Gatekeeper checks use, no shell, and runs exactly three programs with fixed arguments: `ditto`
(to copy a staged app into its own folder), `pkgutil` and `spctl` (package checks, shared with
the admin path), and `/usr/sbin/installer -pkg <its own copy> -target /`.

**Turning it on and off.**
- At launch, when the setting is on (the default) and the helper is not registered, Patched
  registers it. macOS shows its own "background item added" notice and the helper stays off until
  an administrator switches Patched on in System Settings > General > Login Items. Patched shows a
  one-time "Turn On…" banner that opens that page, and a status line in Settings > Updates.
- Settings > Updates > "Update apps that need admin rights" off unregisters it. A helper the user
  switched off in Login Items stays registered and is never switched back on by Patched.
- A copy an organisation installed (Patched.app belongs to another user and has a managed setting) never looks for, offers or installs new versions of itself: the MDM does that. A user can't cause this for
  a copy they own, and faking it would need root (a forced preference).
- Organisations: the managed boolean `AdminHelperEnabled` (domain `im.patched.app`) forces it on
  or off and locks the switch. A managed login items payload (Team ID `Y9352JY7U8`) pre-approves it,
  so managed Macs get it with no prompt at all.
- Only the installed, Developer ID signed Patched.app can register it. Ad-hoc and development
  builds cannot, and the helper refuses to start unless it is itself Developer ID signed.

**Who can talk to it.** The listener sets a code signing requirement that the system checks on
each connection's audit token: `anchor apple generic`, identifier `im.patched.app` or
`im.patched.cli`, leaf `subject.OU` equal to the helper's own Team ID (read from its own
signature at start), and the Developer ID Application and intermediate certificate markers. Both
are signed with the hardened runtime and no entitlements, so another process cannot inject code
into them. Patched in turn only talks to a helper signed as `im.patched.helper` by its own team,
and checks the protocol version first.

**What a request can say.** Two paths: replace the app at `target` with the bundle at
`staged`, install the package at `package` for the app at `target`, or put the version at `staged`
back at `target`. Only the last carries anything more, an administrator's approval (see "Rolling
back through the helper"). Moving an app from the App Store has two requests of its own, with their own
rules (see "Moving an app from the App Store"), and so have installing a new app (see "New apps from a package") and
uninstalling one (see "Uninstalling an app"). The helper
believes neither path:
- `target` must be written plainly as `/Applications/Name.app` or `/Applications/Folder/Name.app`
  (no `//`, `.`, `..`, hidden components or nested apps), contain no symlink, carry no immutable
  flag, have no Mac App Store receipt, and verify (strict, all architectures, nested code,
  revocation) as Developer ID software of the Team ID in its own signature. That Team ID and its
  bundle ID are the pins. Nothing in `/System`, `~/Applications` or elsewhere can be touched.
- `staged` and `package` must be plain absolute paths outside `/Applications`, `/System`, `/Library`
  and the other system folders, contain no symlink, and belong to the connecting user
  (`effectiveUserIdentifier`). A package is opened with `O_NOFOLLOW` and copied from that
  descriptor, so a swap after the checks cannot change what is copied.

**Checks on its own copy.** Everything is copied first into
`/Library/Application Support/Patched/Helper/<random>/`, root-owned 0700, so nothing the user
can write is checked and then used:
- App: every item is given the installed app's owner and group without following a link, and
  loses group/other write and set-user-ID/set-group-ID bits (code signatures do not cover file
  modes, so a genuine app with a set-user-ID bit added would otherwise become a root-owned
  set-user-ID program). Then: symlinks stay inside the bundle, same bundle ID, Developer ID
  signature from the installed app's Team ID, Gatekeeper accepts it as notarised Developer ID,
  and it is **strictly newer** (CFBundleShortVersionString, then CFBundleVersion). The swap is one
  `renameatx_np(RENAME_SWAP)` on the same volume, relative to the helper's folder and to the
  app's folder opened from `/Applications` one component at a time without following a link
  (so a subfolder someone else can write, or `/Applications` itself for an admin, cannot be
  swapped for a link to redirect it), and only if the installed app is still the folder that
  was checked. The installed result is verified again; if it fails, the old app is swapped
  straight back. The only exception to "newer" is putting back the exact build (same code
  directory hash) the helper itself took out of that path in the last hour, which is Patched's
  restore after its own check of the new app failed.
- Package: flat xar, Developer ID Installer chain from the installed app's Team ID, notarised and
  accepted by Gatekeeper for install (the same parsers as the admin path), and it must say which
  version of the installed bundle ID it installs (its Distribution, or a component's PackageInfo
  `<bundle>` entry) with none of them older than the installed app; a package that names no
  version is refused, so no downgrade can hide behind silence. A package that names only itself
  (Zoom's) is refused too, unless Patched's signed install catalogue gives that app's package
  identifier: see "Updates from a package that names only itself". Then Apple's `installer`. Package
  scripts run as root, as they would through Apple's Installer with a password; the trust is the
  same developer's notarised signature that the app itself already carries.

**What a compromised user account can do with it.** Make the helper install a genuine, notarised,
newer release of an app that is already in /Applications, from the developer that signed the
installed copy. It cannot install a different developer's software, an unsigned or ad-hoc app,
anything outside /Applications, an older version without an administrator's password (no silent
downgrade to a known-vulnerable release), or run any command. On a shared Mac that means a standard user can bring system-owned apps up to
date, which is the point. Package scripts are the widest part: a developer's own signed
package can do anything as root, exactly as when an administrator types their password into
Apple's Installer for it.

**Rolling back through the helper.** Added 25 December 2026 (`HelperRollback.swift`). A rollback is
a downgrade, so "strictly newer" cannot protect it, and an unattended one would let anything running
as the user undo a security update. Instead:
1. **An administrator approves each one.** Patched shows macOS's own administrator prompt
   (Authorization Services, `system.privilege.admin`) naming the app and version, and passes the
   authorization's external form. Before it looks at anything else, the helper asks macOS, with no
   interaction allowed, whether that authorization holds the right. A standard user needs an
   administrator's name and password. The right is macOS's own: any process may define a new right
   that does not exist yet, so one of Patched's own could be defined first with weaker rules. Patched
   gives the authorization up, destroying its rights, as soon as the helper has answered.
2. **Only what the helper took out.** When the helper replaces an app it writes a record to
   `/Library/Application Support/Patched/Helper/rollback/` (root, 0700): the app's path, bundle ID
   and Team ID, a SHA-256 over the whole old bundle (every path, file, link and run permission,
   read from the old bundle once it is in the helper's own folder), and the code directory hash of
   the new one. The backup the caller offers must match that digest in the helper's own copy. The
   signature alone would not do, because nested code is checked against its developer and not its
   version, so an older nested tool could be slipped into an otherwise genuine bundle.
3. **Only one step, and only straight back.** The version the helper installed must still be the one
   there; if the app has since updated itself, the rollback is refused (`rollback_not_recorded`).
   There is one record per app, replaced by the next update and removed by going back or by a
   package install.
4. Every check an update gets still applies: Team ID, bundle ID, strict signature, Gatekeeper (so a
   version whose notarisation was revoked stays out), modes and ownership, the atomic swap, and the
   check afterwards. If that last one fails, the newer version goes back as an ordinary upgrade.

Losing or failing to write a record costs only the ability to roll that version back. Versions
replaced before this existed have no record, so Patched does not offer Roll back for them. Returning
to the newer version afterwards is an ordinary upgrade and does not ask. The command line cannot use
the helper, and Update All, automatic runs and recovery never roll back.

**Moving an app from the App Store.** Added 25 December 2026 (`AppStoreSwap.swift`). Some developers
offer the same app in the App Store and on their own website. **Move to Developer's Version…** in an app's
… menu, or **Move…** on its row in Applications, replaces the first with the second, so that Patched can update it.
1. **One app, one person, one question.** Only that menu item and that button start it. Update All,
   automatic updates, notifications and the command line cannot. A note above the Applications list says, until
   it is used or dismissed, how many apps can move; its button only narrows the list to them. The question says what happens to
   the app's settings, and the app is quit only if the question said it would be. It is not offered where
   an organisation manages Patched, because its app licences may come through the App Store.
2. **Only apps on a short list**, `AppStoreSwapList.swift`, compiled into Patched and the helper, so no
   download can add to it and the helper does not take Patched's word for it. An app is listed only when
   it is free in the App Store, nothing bought there would be lost, and both copies have the same bundle ID
   and Team ID.
3. **The old copy must really be the App Store's**: a receipt, the listed bundle ID and Team ID, and a
   strict signature by Apple's Mac App Store certificate. The ordinary update path still refuses App Store
   apps.
4. **The new copy must be the developer's**: the listed bundle ID and Team ID, a Developer ID signature and
   Gatekeeper's approval, checked by Patched and again by the helper on its own copy. Its version is never
   older; where both places number their builds alike (Microsoft Office), nor is its build. It may be the
   same, which nothing else the helper does allows. When the developer offers an installer package, it must
   first be signed by that team and notarised. Patched then takes only the app out of it, as the person at the
   Mac: the package is never installed, none of its scripts run, and nothing else in it is kept.
5. **Data.** Patched never touches the app's data. Where the list says that data stays, the new copy must be
   sandboxed, have every shared container the old one has, and meet the old copy's designated requirement,
   which is how macOS decides that two copies are the same app. Otherwise the question says that the
   developer's version starts afresh.
6. **If the new copy fails its check once installed**, the App Store copy goes back. The helper accepts only
   the exact files it took out (a SHA-256 it keeps in memory), within an hour, and only while the copy it
   installed is still there.

Going back later is an ordinary install from the App Store: **Go Back to the App Store…** shows the app in
Finder and opens its page. The person moves the app to the Bin. The backup of the App Store copy is never
used by Roll back.

What this adds for a compromised user account: it can swap a listed app's App Store copy for its developer's
genuine, current, notarised one. The app then has whatever access the developer's version asks for, which can
be more than the App Store's sandbox allows.

**New apps from a package.** Added 25 December 2026 (`PackageFirstInstall.swift`). Some developers, Microsoft
among them, offer their apps only as installer packages. The app catalogue can list these too. A package's scripts
run as root, and with nothing installed yet there is no signature to compare with, so:
1. **The pins come from the signed list, read by the helper.** Patched passes the install catalogue exactly as it was
   signed. The helper checks the signature with the key compiled into it, the expiry date and the strict format, and takes
   the Team ID, bundle ID and the app's place in `/Applications` from the entry. It takes none of them from the caller, and
   an app that isn't listed with a package is refused. An organisation's own list is not signed by us and can't use this.
2. **An administrator approves each one**, in macOS's own password prompt, by the same grant as a roll back, and the helper
   checks it with macOS before it looks at anything else. So nothing new can be installed silently, and a standard user
   can't add software to a shared Mac. Patched asks only once the package has passed its checks.
3. **The package gets the checks an update's package gets**, first by Patched and then by the helper on its own copy: flat,
   Developer ID Installer from the listed Team ID, notarised, and it must say that it installs the listed bundle ID (or, for a package that names
   only itself, carry the package identifier in the list). Patched
   also requires the version that was offered.
4. **Nothing may be at the app's place already**, looked at again just before Apple's `installer` runs.
5. **Afterwards** Patched checks the installed app: the listed bundle ID and Team ID, Gatekeeper, and a version the package
   named. An app that fails is reported and not called installed. It is left where it is, because undoing a package isn't
   possible. The row says beforehand that the app comes as an installer package.

A package can install more than the app (Microsoft's add their own updater, for example). That is the developer's choice, as
it is when the package is opened by hand. The command line can't install these, and updates afterwards follow the rules for
an update's package.

What this adds for a compromised user account: nothing without an administrator's password. With one, a genuine, notarised
package by the developer our list names.

**Updates from a package that names only itself.** Added 29 December 2026 (`HelperPolicy.checkUpdate`). Zoom's package gives
its own identifier and version but never mentions the app's bundle ID, so the rule above refused every update of it.
- **The helper reads the identifier from the signed list itself**, with the same check as a first install: the signature
  against the key compiled into it, the expiry date and the strict format. Patched only passes the list's bytes. An
  organisation's list, a user's own source and the command line's arguments can't give an identifier.
- **The entry must be the installed app's**: the bundle ID and Team ID the helper read from the app on disk, and its exact
  place in `/Applications`. The package must be signed by that team and notarised, as before.
- **Its version still can't be older.** The version the package gives under that identifier must be no older than the
  installed app, compared as exact numbers; an installed copy whose build is missing
  or differs from the one in its version's brackets is refused. A package that does name the app's bundle ID is judged by that alone, and the list isn't looked at.
- **Without a valid list, today's refusal stands**: missing, expired, altered, or without an identifier for this app.
- **What the helper can't see beforehand** is the bundle ID of the app inside such a package, because the package doesn't say.
  As for a first install, Patched checks the app on disk afterwards. An older signed list that hasn't expired is accepted,
  also as for a first install.

What this adds for a compromised user account: a genuine, notarised, not older package by the developer that signed the
installed app, only where our signed list names that package.

**Uninstalling an app.** Added 29 December 2026 (`AppUninstall.swift`). **Uninstall…** on an app's row in Applications, or in
the Catalogue on an app installed just now, moves that app to the Bin.
1. **One app, one person, one question.** Only that button and its menu item start it. Update All, automatic updates,
   notifications and the command line cannot. An open app is quit only if the question said so. Patched itself, macOS's own
   apps and an app the organisation has a policy for are refused.
2. **Nothing is deleted.** The app goes to the person's Bin and can be dragged back until that is emptied. Its settings,
   documents, and anything it installed elsewhere (a background helper, say) stay, and the question says so. The app's
   signature is not required to be valid, because a damaged or unsigned app must be removable too. It must be a real app
   folder reached through no link, and still the same folder just before it moves.
3. **An app owned by the system or another account** needs the helper and an administrator's password each time, by the same
   grant as a roll back, which the helper checks with macOS before it looks at anything else. The helper puts nothing in
   the Bin: it puts the caller's own copy of the app in the app's place, and the caller's own Patched then moves that. It
   does so only for an app directly in `/Applications` or one folder down, with the bundle ID that was asked for, and only
   when the caller may already take things out of that folder. So a standard user can't come to own an app that other
   accounts open.
4. **The original is never changed, only replaced by a checked copy.** macOS's App Management protection refuses a change of
   owner on an installed app, even to root, so the helper copies the app into its root-only folder (a clone, which takes no
   space, where the volume can; otherwise only with room for it) and gives away the copy, without set-user-ID and
   set-group-ID bits. It refuses an app with a file that also has a name outside it (whose contents the copy would give
   away), a pipe, device or socket, a locked file, or anything on another volume. The copy must have the same bundle ID,
   version and signature hash, and the same files by name, kind and size (not by content). One atomic swap, the one updates use, then puts it
   in place, and the helper deletes the original. If anything fails before the swap, the original is still there and only the
   copy goes. If the helper is killed, a complete app is in place either way, and a spare may be left in the helper's folder. Someone
   who already owns the app, or can change `/Applications`, could still race the copy; the copy goes only to a person whose
   administrator approved it, and the swap refuses if the app's folder is no longer the one that was checked.
5. **iPhone and iPad apps** from the App Store have no `Contents` folder. For uninstalling only, their bundle ID is read from
   the one real app in their `Wrapper` folder. Updates still leave them to the App Store.

If the move to the Bin fails after the swap, the app is still installed, but belongs to the person, and Patched says it is
still installed. What this adds for a compromised user account: nothing without an administrator's password. An
administrator's account can already drag its own apps to the Bin.

**Not done by the helper.** Rollbacks of installer packages, Patched's own self-update, updates of App
Store apps, any other fresh install, Homebrew, and anything outside /Applications.

**Proof.** The path and version rules, reply format and the installer's routing are checked with
a fake helper (`HelperChecks.swift`). The daemon itself, the XPC requirement and SMAppService
registration need a signed build on a real Mac: `scripts/admin-helper-runbook.md`. An outside
security review is still wanted before organisations rely on it (PLAN.md Phase 4).

## Admin updates

Phase 2b is built in two parts, each with its own switch: installer packages are on
by default, root-owned app replacement is off by default. With both off, everything
above is exactly as before (root-owned apps say "needs admin, update this app
manually").

- **Root-owned apps**: `PATCHED_ENABLE_ADMIN_UPDATES=1`, or the hidden
  `--enable-admin-updates` flag on `patched update` / `rollback`. **Untested, and known
  not to work for ad-hoc-signed builds**: on macOS 27 the owner's probe got macOS's
  prompt and a granted authorization, but `FileManager(authorization:).replaceItemAt`
  then failed with NSCocoaErrorDomain 512 / POSIX EIO, for a root-owned folder and
  for a single root-owned file. Patched reports this as `admin_replace_unavailable`
  ("update this app manually") and changes nothing. Re-tested on 18 November 2026
  with a Developer ID build: it still fails with EIO, so it stays off and nothing
  else builds on it. There is no fallback to `osascript`, `do shell script`,
  `sudo` or any other way of running commands as root.
- **Installer packages**: on by default since 9 November 2026;
  `PATCHED_ENABLE_PKG_UPDATES=0` turns them off. This does not depend on Patched's
  own signing, because Apple's Installer does the installing and asks for the
  password. The package checks were run against a real notarised vendor package
  (DisplayLink 17.1): the right Team ID passed and a wrong one was refused.

**When either part can be used.** Only for an explicit action by the person at the Mac: a
click on one app's "Update (admin)", "Update (installer)" or "Roll back" in the app,
or a typed `patched update` / `rollback`. Update All never uses it (it skips such
apps and marks them, and it is equally unprivileged when started from the menu-bar item
or the notification's "Update All" button, which are explicit clicks on the same code),
the notification's button installs only the updates it advertised (their path, version and
build travel in the notification) that are still on offer after a fresh recheck, and
otherwise installs nothing and opens Updates, a click on a fresh launch or during a check
waits for a successful check and is dropped if that check fails or is cancelled (the
menu offers Cancel), scheduled checks install nothing unless the opt-in automatic updates setting is on (see "Automatic updates" below, which never uses admin rights or the installer package path either), and recovery never
uses admin rights. From the CLI it refuses with `needs_interactive_admin` when the
login session has no screen (for example SSH) or another user is at the screen.
macOS asks once per update. With the privileged helper on (see "Privileged helper" above), the
helper does these updates instead, without asking; without it, nothing runs as root in the
background, and there is no daemon, `sudo`, `installer` command or shell.

**Root-owned apps (zip and dmg).** Everything in "What is checked for every
update" still applies, up to and including the verified staged app. Then:

1. The installed app is copied, as you, into the backups folder, and the copy must
   verify as the installed version (signature, Team ID, bundle ID, version) before
   anything privileged happens. If it cannot be copied or does not verify, the
   update is refused and macOS is never asked.
2. macOS's own prompt (`NSWorkspace` authorization) grants one replacement, and
   `FileManager(authorization:)` replaces the app with the verified staged copy.
   Staging is in the private downloads folder on the same volume.
3. The installed app is checked again (signature, Team ID, bundle ID, version and
   Gatekeeper), and its new owner is recorded.
4. If it fails, the verified backup copy is put back through the same grant and
   checked. If that fails too, nothing is deleted: the journal stays, and the
   message says where the backup is and how to put it back by hand.

Rollback of an admin-owned app uses the same steps (with the helper on, see "Rolling back through
the helper"). Immutable, append-only and
SIP-restricted files are refused even with admin rights.

**Installer packages (`.pkg`).** Package scripts run as root under Apple's
Installer and cannot be avoided or inspected, so the package must earn that:

1. Length and hashes as for any download, and Sparkle EdDSA when the app pins a key.
2. A flat package only (one xar file); bundle-style folders and symlinks are refused.
3. `pkgutil --check-signature` must show "signed by a developer certificate issued
   by Apple for distribution" and exactly the chain "Developer ID Installer: … (TEAM)",
   "Developer ID Certification Authority", "Apple Root CA", where TEAM is the
   installed app's Team ID. Apple-signed packages, application certificates,
   untrusted, unsigned and any output the parser does not recognise are refused.
4. `spctl --assess --type install` must accept it as notarised Developer ID with the
   same Team ID as origin; an overridden assessment is refused.
5. The package is made read-only and its hash is checked again just before it is
   handed to Apple's Installer (`open -a /System/Library/CoreServices/Installer.app`),
   which shows its own window and admin prompt.
6. Afterwards the installed app must be the offered version, strictly newer, signed
   by the same Team ID and accepted by Gatekeeper. If Installer did not change it
   (cancelled, still open, or after the 30-minute wait), nothing is verified and
   nothing more happens.

**Developer packages for root-owned apps.** A root-owned app (for example Google
Chrome after its "update for all users" step, or an MDM install) whose normal update
source offers a zip or dmg can be updated through the developer's own signed package
instead, by the installer package path above. This is a new download source:

- The package URL comes only from a compiled-in table, `VendorPackages`
  (`Sources/UpdateSources/VendorPackages.swift`), keyed by exact bundle ID; nothing
  is read from disk or the network to build it. Today it has one entry,
  `com.google.Chrome` at
  `https://dl.google.com/dl/chrome/mac/universal/stable/gcem/GoogleChrome.pkg`
  ("Developer ID Installer: Google LLC (EQHXZ8M8AV)", notarised). Each entry also
  pins where the package installs the app (`/Applications/Google Chrome.app`) and the
  developer's Team ID (`EQHXZ8M8AV`): the route applies only to an app at exactly that
  path (after collapsing `//`, `.` and `..`) whose own Team ID is that one, and so the
  package's Developer ID Installer Team ID must be that one too. A copy anywhere
  else, or signed by anyone else, is refused `needs_admin` as before.
- It is used only when all of these hold: installer packages are on, the action
  carries an `AdminInteraction` (one app's Update… click, or `patched update <app>`),
  the offer is not already a `.pkg`, and Patched's own preconditions find that it
  cannot replace the installed app itself (`needs_admin`). A user-owned copy is
  updated the ordinary way. Update All (window, menu, notification, `--all`) and
  automatic updates never use it; the app marks such rows "Needs admin" and leaves
  them out of Update All, and `--all` answers `needs_admin_approval`. With the
  experimental replacement also switched on, the package route comes first.
- The version on offer still comes from the app's normal check (Homebrew, for
  example). Only the download is replaced: HTTPS only, with the same redirect rules,
  a size ceiling for the route (1 GiB, also applied to the server's Content-Length
  before any of the body is accepted), and none of the original download's length,
  hashes or signature, which describe a different file. An app that pins a Sparkle
  key fails closed, because the package carries no EdDSA signature.
- Steps 2 to 4 above apply unchanged: flat package, Developer ID Installer chain for
  the installed app's Team ID, notarised for that Team ID. Only then is the package
  expanded with `pkgutil --expand` into a private folder under the transaction's
  downloads, and one file is read back: `Distribution`, a regular file opened
  without following symlinks or blocking (a FIFO is refused), at most 1 MiB, parsed as XML with external entities
  off. It must name this exact bundle ID (`<pkg-ref id=… version=…>` or
  `<bundle id=… CFBundleShortVersionString=…>`) with one version, and that version
  must be the offered version or newer. A missing or unreadable Distribution is
  `package_malformed`; no version, conflicting versions, another bundle ID only, or
  an older version is `package_version_mismatch`. Apple's Installer is never opened
  after either.
- **The URL is unversioned.** It may serve a newer build than the one the check
  offered, or (after a rollback by the vendor, or a stale cache) an older one. The
  Distribution check refuses an older one before Installer opens. For a newer one,
  the version Patched expects afterwards becomes the package's version (the app's
  own version when the Distribution gives it), recorded in the journal before
  Installer opens, so step 6 and `recover` require exactly what the package said it
  contains. The app's own updater may also move the installed app on during the
  download: immediately before Installer opens, the installed app is read again and
  the update is refused (`not_newer`) unless the package's version is strictly newer
  than it, by the same rules as the check afterwards. The Distribution is part of the signed package, so this version comes
  from the same Developer ID Installer signature as everything else in it.
- The running-app rule is the package path's: the app itself running is refused
  before anything is downloaded (`app_running`); the window then asks to quit,
  update and reopen, and `patched update --quit` asks it to quit. It is reopened only
  after the result verifies.

**No rollback for packages.** A package can install more than the app (launch
daemons, kernel or system extensions, files elsewhere), so putting back only the old
`.app` would leave a mismatched install. Rollback is therefore not supported after a
`.pkg` update: `patched rollback` refuses with `rollback_unsupported`, `patched
backups` marks the copy, and the app shows "Roll back isn't supported for installer
packages." A read-only copy of the previous app is still taken before Installer opens
when possible, and kept, so it can be restored by hand. If Installer installs
something that fails verification, that copy is kept for the same reason.

**What the admin path adds to what is trusted.** Apple's authorization prompt and
`FileManager(authorization:)`, Apple's Installer and `installd`, and the scripts
inside a package signed with the installed app's Developer ID Installer Team ID and
notarised by Apple. For a developer package route, also the HTTPS host in
`VendorPackages` that serves the package (any HTTPS redirect target is accepted, as
for other vendor downloads; the signature, Team ID, notarisation and Distribution
checks are what bind the bytes to the developer), and `pkgutil --expand` reading a
package that has already passed those signature checks.
