# Patched

Patched is a free, open-source Mac app updater from Patched Limited, a company
registered in the Isle of Man. There is no paid support. The source is licensed under the GNU General Public
License, version 3 only (GPL-3.0-only). Copyright © 2026 Patched Limited. See
[LICENSE](LICENSE), [NOTICE](NOTICE) and [TRADEMARKS](TRADEMARKS.md), including the
Installomator attribution. Releases up to and including v0.2.4 were released under
the Apache License 2.0 and remain so.

The "Patched" name, logo and icon are trademarks of Patched Limited and are not covered
by the GPL. See [TRADEMARKS](TRADEMARKS.md).

Patched checks installed apps for updates, obtains update information from
configured sources, verifies downloaded apps, and is designed to replace an app
with a recoverable transaction. Its Swift package requires Swift 6 and macOS 13
or later.

<!-- Raw HTML so the 2x screenshots display at their natural size; these paths are
     relative to the repository root, where the export promotes this file. -->
<p><img src="docs/images/patched-updates.png" width="760" alt="The Updates screen in Patched, with 45 apps checked and none needing an update, listing installed apps with their version, update source and Roll back buttons. The sidebar has Updates, Applications, History, Help and Support and Settings."></p>
<p>
<img src="docs/images/patched-menu.png" width="250" alt="The Patched menu bar menu showing two updates available and an Update All option.">
<img src="docs/images/patched-applications.png" width="500" alt="The Applications screen in Patched, listing installed apps with their version, update source and status, with a search box, the filters All, Updates, Up to date, No source and Hidden, and an Export CSV button.">
</p>
<p>
<img src="docs/images/patched-settings.png" width="370" alt="The Updates page of the Settings window in Patched, with Install updates automatically and Also update Patched itself switched on at 02:00, and Make open apps update set to after one Not Now with a one-minute countdown.">
<img src="docs/images/patched-help.png" width="380" alt="The Help and Support screen in Patched, naming Patched Limited, with Buy me a coffee, Report a problem, Contact the developer and Source code buttons.">
</p>

## Requirements

Patched needs a Mac with Apple silicon running macOS 13 or later. Intel Macs are
not supported. Building from source needs Swift 6.

## Download

The latest release is on [GitHub Releases](https://github.com/birdseeed/patched/releases/latest)
and [patched.im](https://patched.im), or install it with Homebrew (see
[Install a release](#install-a-release)). Releases are signed with my Developer ID
(Team ID `Y9352JY7U8`) and notarised by Apple, so they open normally the first time.
Once installed, Patched keeps itself up to date.

## Build from source

On macOS with Swift 6 installed, build with:

```sh
swift build
/bin/bash scripts/build-app.sh
open dist/Patched.app
swift run patched check
```

The app bundle includes the `patched` CLI. The final command runs a read-only
check directly from the source tree. See [packaging/README.md](packaging/README.md)
for local packaging options.

For contributors, `./scripts/verify.sh` runs the complete local build and checks.
The gate requires Node 22 or later for an independent source guard. Private
reference catalogue checks run only when their reference tree is present; the
public source tree contains everything needed for its own gate.

## Using the app

The Updates screen provides **Update**, **Update All**, **Roll back** and
**Recover**. Roll back puts the previous version of the app bundle back; it does not
touch the app's data (Application Support, its container, preferences), so if the
newer version migrated that data on first launch, the older one may not read it.
Roll back is most reliable straight after an update; for data, use Time Machine. Patched checks when it opens and every three hours while it runs
(a recent check within ten minutes suppresses the opening check). Scheduled
checks only report available updates and notify you; they do not install them, unless you switch on
**Install updates automatically** in Settings (off by default, once a day at a time you choose, within 6 hours of it and not past midnight; see [Automatic updates at a set time](#automatic-updates-at-a-set-time)).
Use **Open at login** in Settings to have the installed app start when you log in.
Settings also shows whether notifications are on, with a button to open macOS
Notification Settings.

A **major upgrade** (a new major version, which may need a new or paid licence) is shown as "Upgrade available" with an **Upgrade…** button, and installs only after you confirm it for that one app. Update All, automatic updates and `patched update --all` leave it alone. Patched follows the developer's own Sparkle markers when the feed has them (`sparkle:minimumAutoupdateVersion` and `sparkle:informationalUpdate`); otherwise a rise in the first number of the version (2.10 to 3.0, or 2025.3 to 2026.1) counts as a major upgrade. Rapid-release numbering such as 134 to 135 does not.

**Long-term and test versions** stay on their own line. Firefox ESR and Thunderbird ESR are offered only ESR releases, and moving to a new ESR generation counts as an upgrade. If Patched can't tell whether a copy of Firefox or Thunderbird is the regular version or ESR, it offers nothing. When Homebrew has a long-term or test version of an app under the same name (Blender LTS, or the 1Password beta), Patched offers that line's own updates where it can, and never moves the copy to the regular version unless you choose **Upgrade…** for it. A test copy that nothing in the app or in Homebrew's records marks as one can't be recognised. An app that names its own update feed keeps following that feed.

Patched covers more than 1,600 apps. That is a tested figure, not a count of a list: see [how it is worked out](docs/app-coverage.md).

**What's New** beside an update shows the developer's release notes before you install anything. They come from the app's Sparkle feed, the GitHub release its download belongs to, or the App Store; apps whose source has none don't have the link. Notes are written by other people, so Patched shows them as plain text: no images, scripts or clickable links. When they are on a page of their own, Patched fetches that page only when you press What's New, sending nothing about you, and **Open in Browser** takes you to the original.

To pass over one bad release, choose **Skip Version** in an app's … menu. The app stays listed as skipped, and Update All, automatic updates, the menu's count, notifications and `patched update --all` leave that version alone until the developer offers a different one. **Stop Skipping** in the same menu brings it back. If a version you skip is marked critical by its developer or is on Patched's security fix list, the row says so. Rolling an app back, in the window or with `patched rollback`, skips the version it was rolled back from, so an automatic run doesn't put it straight back; `patched update <app>` still installs it.

Mac App Store apps are reported but never installed by Patched: it asks Apple's public App Store lookup for the latest version (only the bundle IDs of your App Store apps are sent, and only to Apple; hide an app on the Applications screen, or ignore it in the catalogue, to stop that) and tells you to update it in the App Store.

Some apps are offered both in the App Store and by their developer. For the ones Patched has checked, the Applications screen has a **Move…** button beside the app (**Move to Developer's Version…** in its … menu). It replaces the App Store copy with the developer's own, and Patched keeps it up to date from then on. Patched asks first and says whether your settings stay or you will need to sign in again. It is always your choice, one app at a time, and it needs the admin helper, because App Store apps belong to the system. To return, choose **Go Back to the App Store…** in the app's … menu. Apps you paid for in the App Store, and apps with App Store purchases the developer's version would not honour, are not offered. Microsoft's Word, Excel, PowerPoint, Outlook, OneNote and Windows App can move; if you pay for Microsoft 365 through Apple, check first that the subscription shows in your Microsoft account. OneDrive can't, because Microsoft makes its two versions as separate apps. See `THREAT-MODEL.md`, "Moving an app from the App Store".

Patched keeps a small curated catalogue of per-app knowledge: update feeds for apps that don't publish their own (ChatGPT and Ghostty), the Homebrew cask to use where matching can't confirm one, helpers that are updated with another app (such as Acrobat Distiller), and developer installer packages for apps owned by the system (Google Chrome). A copy is built into the app. At most once a day Patched also makes one anonymous request for the current version, [`catalogue/catalogue.json`](catalogue/catalogue.json) in this repository (from `raw.githubusercontent.com`, with its `.sig`), so it can learn about more apps without a new release. It uses a downloaded copy only if its Ed25519 signature verifies with the release key built into Patched, it has not expired, and its serial is not lower than one already accepted; otherwise it keeps the last good copy, or the built-in one. The catalogue only says where to look: every update still has to pass the usual Team ID, notarisation and Sparkle signature checks. An entry in your own `catalogue.json` for the same app always overrides it.

When an app's own update feed is missing, unreadable or not https, Patched uses the app's Homebrew cask instead, if one is confirmed as the same app. It doesn't do this for an app that only accepts updates signed with its developer's Sparkle key, because Homebrew can't supply that signature.

Some apps, including several Mac admin tools, publish updates only as GitHub releases. Patched keeps a second signed list of those, [`catalogue/github-apps.json`](catalogue/github-apps.json), fetched and verified under the same rules, and starts with Jamf Compliance Editor and Jamf Printer Manager. For each listed app that you have installed, a check makes one anonymous request to GitHub for that repository's latest release (`api.github.com/repos/<owner>/<name>/releases/latest`). Drafts and prereleases are ignored. If the release has more than one file that could be the app for your Mac, Patched says so rather than guess. The download must match the size GitHub gives, and its SHA-256 digest when GitHub gives one, then pass the usual Team ID, notarisation and version checks. GitHub allows 60 anonymous requests an hour from one public IP address, which an office shares: when that runs out, Patched uses the last release record it read, up to a week old, and asks again later. To add a source yourself, choose **Add Update Source…** from the app's … menu on the Applications screen (shown when Patched found no source, or one it can't use) and paste its Sparkle feed address or GitHub repository. Patched looks the source up first and saves it only if it answers with a release for this Mac. It is kept in your own `catalogue.json` (in `~/Library/Application Support/Patched/Updater`), which you can also edit by hand: `{"version": 1, "apps": [{"bundleID": "com.example.app", "source": {"github": "owner/name"}}]}`.

If MacUpdater was used on this Mac, the Updates screen offers once to import from it, and **Settings > General** keeps an **Import from MacUpdater…** button. Patched then reads MacUpdater's settings and its list of found apps (`~/Library/Preferences/com.corecode.MacUpdater.plist` and `~/Library/Application Support/MacUpdater/savedAppInfo3.plist`), shows the apps you ignored there so you can hide them in Patched, and lists the apps it can't check. The files are read only when you click, never changed, and nothing in them is sent anywhere. Apps MacUpdater had only snoozed, and single updates you skipped there, are not carried over.

If Patched finds no update source for an app, or only an unconfirmed one, its … menu on the Applications screen has **Report Missing App…**. A click checks that app again, copies a short report to the clipboard and opens a pre-filled issue on this repository in your browser. The report holds the app's name, file name, bundle ID and version, the Patched and macOS versions, and the `patched check --explain` reasoning for the app (the feeds it looked at and the App Store storefront it used). It never includes the app's full path or your account name. Patched sends nothing itself: you read the issue and choose whether to submit it, or paste the report into an email to hello@patched.im instead.

Patched also tells you when a newer Patched release exists. On the same schedule (when it opens, every three hours and on Check Now) it makes a single anonymous request to GitHub for the latest release of this repository (`api.github.com/repos/birdseeed/patched/releases/latest`). The request carries no identifying data beyond a plain `Patched/<version>` User-Agent. If the release is newer than the app you are running, the menu and the Updates screen show "Patched &lt;version&gt; is available" with a **Download** button, and you get one notification per new version. Download opens that release's page on GitHub in your browser, only when you click it.

Patched also tells you when a macOS update is waiting. On the same schedule, and on a plain `patched check`, it makes one more anonymous request, to Apple's public list of OS versions (`gdmf.apple.com/v2/pmv`), with the same plain `Patched/<version>` User-Agent and nothing else. It only counts versions that list your Mac. It also reads `/Library/Preferences/com.apple.SoftwareUpdate.plist`, which needs no network, and uses that on its own when Apple's list cannot be reached. A pinned macOS row at the top of Updates shows the update, and **Open Software Update** opens System Settings, where Apple's own updater installs it. **What's New** and **Security notes** open Apple's own pages in your browser; Patched makes no requests to them. Patched never downloads or installs macOS, and Update All, automatic updates and `patched update` leave the macOS row out. A new major version is shown without notifications; for an update within the version you run, you get one notification, and Settings can remind you every 1, 3 or 7 days (off by default).

Patched can also update itself, normally only when you ask. Next to **Download** there is an **Update** button (and an **Update…** button on the notification). It asks "Update Patched to &lt;version&gt;? Patched will quit and reopen." and does nothing until you confirm. Then it downloads that release's ZIP from GitHub, checks it against an Ed25519 signature made with my release key (the public half is built into Patched), checks the new app's bundle ID, version and code signature, swaps it in for the running Patched, keeps the previous version as a backup, and reopens. If any check fails, the installed Patched is left as it was. If replacing Patched would need administrator rights, it opens the release page instead. Scheduled checks, Update All and the command line never install Patched. The one exception is the opt-in "Also update Patched itself", which works with or without automatic app updates (see below).

Patched keeps its update state and backups in
`~/Library/Application Support/Patched/Updater`, and its cache in
`~/Library/Caches/Patched/Updater`. First use migrates legacy `mac-updater`
state without overwriting an existing destination. An unfinished transaction
must be recovered before migration can finish. See
[THREAT-MODEL.md](THREAT-MODEL.md) for migration and recovery details.

Backups are the version an update replaced, kept so you can roll back. Each app's backup
is replaced at its next update, and big apps can add up to gigabytes. **Settings > Updates
> Backups** shows what they use and has a **Keep backups** choice: until the app's next
update (the default, which never deletes anything extra), for 30 days, for 7 days, or
don't keep. Older backups are deleted after a check or an update run; with "Don't keep" an
app's backup goes as soon as its update has finished. **Delete Backups…** clears them all
after you confirm, and **Show in Finder** opens the folder. A backup that an unfinished
update, roll back or recovery still names is never deleted, and nothing is deleted at all
while a journal cannot be read or a transaction is not finished. Patched's own previous
version (kept after a self-update, only to be put back by hand) follows the same rules.

## Automatic updates at a set time

Off by default. "Install updates automatically", in first-run setup and in Settings (the
same setting), installs updates once a day at a time you choose (02:00 unless you change it). It is the one exception to "nothing installs
until you choose Update", and it only happens if you switch it on.

It installs what Update All installs: updates to apps you can replace without admin rights
and, while the admin helper is on (see "Apps owned by the system"), apps owned by the system and
installer packages too, rechecked just before each install with every usual check. It never installs
major upgrades, hidden apps or Mac App Store apps (nor, with the helper off, installer packages or apps
that need admin rights), and it installs
Patched itself only with the box below ticked. It never quits an app unless you or your organisation turn on
enforced updates (below), and it never force quits: otherwise open apps are skipped, listed in the summary and still
offered on the Updates screen. Patched checks at the chosen time (within about a minute of it) and runs then, at most once a day.
If the Mac was asleep or Patched was not running, it still runs at the first check within
6 hours of that time, and not past midnight (a 23:00 setting has one hour), otherwise it waits
for the next day. It does not wake the Mac. It waits while an install, roll back or recovery
is running, while installing is blocked or a question is open, and skips a check that mostly
failed offline. Updates it leaves out are announced in the usual "updates available"
notification. You get one summary notification, only when something was updated, failed or
was skipped because the app was open. Roll back works as for any update.

"Wait before installing new versions" (Settings › Updates, 1 day unless you change it; off, 1, 3 or 7 days) gives a
broken release time to be pulled before it reaches your Mac. Update All and automatic updates leave a new version of
an app alone until this Mac has known about it for that long, timed by its own clock from the check that first found
that exact version (no date from a feed is used). The row says "New version. Update All and automatic updates wait
until …", and its button reads **Update Now**: a click on one app never waits. Two signals skip the wait, because they
come from someone who knows: a release the developer marks critical in their Sparkle feed (`sparkle:criticalUpdate`,
including one skipped on the way to a newer release), and a release on Patched's signed security fix list
(`catalogue/security-fixes.json`, signed with the release key like the catalogue and read every few hours). Patched
does not read release notes for words like "security". A newer version that turns up between a check and the run
starts its own wait. History notes "2 new versions waiting" on a run that left some for later.

"Make open apps update" (enforced updates, in Settings › Updates, off by default and only while automatic updates
are on) is for Macs where some apps are open almost all the time, so the daily run would skip them for ever. With it
on, an open app the run would have updated is asked about instead, in a small Patched window: "Google Chrome needs to
quit to update." with **Update Now** and **Not Now (2 left)**. Each Not Now uses one of the Not Nows you allow for that
update, and the question comes back at the next daily run, not sooner. A newer version of the app starts a fresh count.
When none are left the window counts down: "Google Chrome will quit in 10:00 to update." At zero, or on Update Now,
Patched asks the app to quit, updates it and opens it again, as a confirmed Update does. It only ever asks politely
and never force quits: an app that stops to ask about unsaved work stays open, History says "Couldn't quit, app is
waiting for you", and it is tried again at the next daily run. Several open apps share one question and one countdown.
Patched only asks, and the countdown only runs, while someone is at the Mac (screen unlocked, awake, recent keyboard
or mouse use); a run at 02:00 with nobody there asks at the first check after you are back. Only apps the daily run
would install are ever asked about: never App Store apps, hidden apps or Patched itself, and never installer
packages or apps that need admin rights unless the admin helper is on. History records each Not Now and each "Quit after the final deferral".

"Also update Patched itself", beside it (off by default), lets the daily run at the same chosen
time update Patched. It works on its own: with automatic app updates off, the run at that time
installs no app updates and only updates Patched. With both on, it happens after that run's app
updates have finished. Either way it happens only when nothing else is going on: no other install, roll
back, recovery or Self Service install, and no open question. Patched waits until this Mac has
known about that exact release for at least 24 hours, timed by its own clock from when its
release check first reported it (no date from GitHub is used), so in practice it is installed
at the first daily run after that. Nothing asks you to click: while this is on, Patched does not post the usual "Patched … is
available" notification for a release it will install, and once it has updated itself the reopened
Patched posts a single "Patched was updated to …" notification. "That exact release" means the version and the two files
GitHub lists for it, told apart by each file's GitHub asset id (and its digest, when GitHub
gives one): a newer version, a file replaced under the same name, or a release that a check here saw
disappear before it was published again all start the wait again. It installs only when the latest release
check (at most a few hours old) reached GitHub and still offered that exact release; if that check
failed, nothing is installed that day. Setting the clock back after a release was first seen never
shortens the wait, but moving it forward does, as with any wait timed by the clock (and so does a
clock that was behind when the release was first seen and is then corrected). The wait is best-effort: it depends on GitHub's asset ids, and a
release without them (or with a malformed digest) can still be installed with Update, just not
automatically. It uses
exactly the same download and checks as clicking Update (see above), then quits and reopens,
and the run is recorded in History. If anything fails, Patched stays as it is, opens nothing,
and the usual Update button stays on offer (the next check announces it as usual). A release that was tried automatically and failed
(or installed but could not reopen Patched) is not tried automatically again: Update still
installs it, and a newer version or a new upload is tried as usual. Pressing Stop during the
run also cancels Patched's own update that day. Update All, ordinary checks and the command line still never
install Patched. Updating Patched by hand works as soon as a version appears, and once, after
you update Patched by hand, the Updates screen offers to turn this on ("Turn On" or "Not Now";
it is not shown again either way, nor when your organisation manages these settings). Turn on
ticks only this box; it never turns on automatic app updates.

An organisation sets this with a configuration profile that manages the `im.patched.app`
preference domain (managed preferences). A minimal payload, with a placeholder UUID to replace:

    <dict>
      <key>PayloadType</key><string>com.apple.ManagedClient.preferences</string>
      <key>PayloadVersion</key><integer>1</integer>
      <key>PayloadIdentifier</key><string>com.example.patched.automatic-updates</string>
      <key>PayloadUUID</key><string>00000000-0000-0000-0000-000000000000</string>
      <key>PayloadContent</key>
      <dict>
        <key>im.patched.app</key>
        <dict>
          <key>Forced</key>
          <array><dict>
            <key>mcx_preference_settings</key>
            <dict>
              <key>AutomaticUpdatesEnabled</key><true/>
              <key>AutomaticUpdatesTime</key><string>02:00</string>
              <key>AutomaticSelfUpdatesEnabled</key><false/>
              <key>OpenAppDeferrals</key><integer>3</integer>
              <key>OpenAppCountdownMinutes</key><integer>10</integer>
              <key>AppUpdateWaitDays</key><integer>3</integer>
            </dict>
          </dict></array>
        </dict>
      </dict>
    </dict>

Ready-made profiles, a Jamf Pro settings form and a guide for Jamf Pro and Intune are in
[docs/organisations](docs/organisations/README.md). Writing to `/Library/Managed Preferences` by
hand is for testing only.

| Key | Type | Meaning |
| --- | --- | --- |
| `AutomaticUpdatesEnabled` | Boolean | `true` turns it on, `false` turns it off. |
| `AutomaticUpdatesTime` | String | Time of day as `HH:mm`, 24-hour, for example `02:00`. |
| `AutomaticSelfUpdatesEnabled` | Boolean | `true` updates Patched itself in the daily run, whether or not automatic app updates are on; `false` never does. |
| `OpenAppDeferrals` | Integer, 0 to 10 | Enforced updates: how many times an open app's update may be put off before the final countdown. 0 or absent: off, open apps are skipped. Only works while automatic updates are on. |
| `OpenAppCountdownMinutes` | Integer, 1 to 60 | Length of the final countdown. Default 10. |
| `HomebrewRecords` | Boolean | `false` stops Patched running Homebrew after it updates an app that Homebrew installed. Default `true`. |
| `HomebrewPackages` | Boolean | `true` lists updates for Homebrew's command-line packages. Default `false`. |
| `AppUpdateWaitDays` | Integer, 0 to 30 | Days Update All and automatic updates wait after a new version of an app is first seen. 0: no wait. Default 1. Critical and listed security releases, and Update Now, never wait. |
| `AllowSkippingVersions` | Boolean | `false` hides Skip Version and offers versions skipped before again. Default `true`. |
| `AppPolicies` | Array of dictionaries | Apps Patched must not update (`hold`) or must not update past a version (`pin`). See [Holding or pinning an app](docs/organisations/README.md#holding-or-pinning-an-app). |
| `StatusReport` | Boolean | `true` writes a file on this Mac listing the apps that need updates, for the organisation's own MDM to read. Patched sends nothing itself. Default `false`. See [Reporting](docs/organisations/README.md#reporting). |

A managed value locks that control in Settings with "Set by your organisation". A value of the
wrong type is not used. For `AutomaticUpdatesEnabled` and `AutomaticSelfUpdatesEnabled` that fails
closed: that setting is off and locked, and Settings says so. When the organisation turns
automatic updates off (or sets an invalid value) and does not manage `AutomaticSelfUpdatesEnabled`,
Patched's own automatic update is off and locked too; set `AutomaticSelfUpdatesEnabled` to `true`
to keep Patched updating itself while app updates stay manual. A time that is not exactly `HH:mm` (`2:00`, `24:00`
and `02:00:00` are all refused) is ignored: the user's own time, or 02:00, applies and Settings
says a managed value was ignored. An invalid `OpenAppDeferrals` or `OpenAppCountdownMinutes` (a string, any number that isn't a whole number,
a boolean or a number out of range) fails safe the other way, by quitting nothing: enforced updates are off and
locked, and Settings says the value was ignored. An invalid `AppUpdateWaitDays` keeps the default 1-day wait, locked,
and Settings says so. An invalid `HomebrewRecords` or `HomebrewPackages` is off and locked. An invalid `AllowSkippingVersions` is ignored, so skipping stays available. Only values that are forced count, so a plain user default never locks anything.
See `THREAT-MODEL.md`, "Automatic updates".

## Apps installed with Homebrew

Patched recognises apps you installed with Homebrew and says so in Applications. After it updates one, it tells
Homebrew, so `brew upgrade` doesn't offer the same version again. For an app that updates itself, Homebrew only
rewrites its record (this needs Homebrew 7.0.18 or later). For any other app Homebrew puts its own copy of the same
version in place while the app is closed, and Patched checks that copy exactly as it checked its own. If anything about
it is different, Patched's copy goes back. Where Homebrew would need an administrator, or would run an installer or a
script, Patched leaves the record alone and the result says that Homebrew still lists the old version. Turn all of this
off with **Settings > Updates > Keep Homebrew's records up to date**.

**Show updates for command-line packages**, in the same place, is off by default. It adds a Homebrew list to the
sidebar with the packages that `brew outdated` reports. Homebrew supplies these updates and Patched can't check them for
a developer's signature, so they are never part of Update All on the Updates screen, automatic updates or notifications.
Each one updates when you click it.

When you uninstall one in Patched, Homebrew's record of it goes too. If Homebrew would do more than that, such as run a
script, Patched leaves it alone and shows you the command to run.

Patched only runs a Homebrew that belongs to your account, at `/opt/homebrew` or `/usr/local`, and never gives it a
password.

## Uninstalling an app

Each app on the Applications screen has an **Uninstall…** button, and so does an app you have just installed from the
Catalogue. Patched asks first, quits the app if it is open, then moves it to the Bin. You can drag it back until you empty
the Bin. Only the app goes: your settings, your documents and anything the app installed elsewhere stay on your Mac.

An app owned by the system or another account needs the admin helper, and macOS asks for an administrator's password each
time. Patched doesn't offer this for macOS's own apps or for apps your organisation has set a policy for. To remove Patched itself,
use **Uninstall Patched…**. See `THREAT-MODEL.md`, "Uninstalling an app".

## Apps owned by the system

Some apps are installed for every user and owned by the system (Google Drive, Microsoft apps
installed by an administrator, anything your organisation deployed). Patched can't replace those
as you, so it includes a small admin helper that does it for them. It is on by default: after you
install or update Patched, macOS shows a "background item added" notice, and Patched shows a
**Turn On…** banner on the Updates screen that opens System Settings > General > Login Items. Allow
Patched there once (it asks for an administrator's password) and those apps then update like any
other, in Update All and in automatic updates, with no password. **Not Now** hides the banner.

The helper only ever installs a newer version of an app that is already in /Applications, signed
by the same developer as the copy you have and notarised by Apple. It never
installs anything else and never runs commands.

You can roll these apps back too. macOS asks for an administrator's password each time, and the
helper only puts back the exact version it replaced, while the version it installed is still
there. Apps it updated before this was added can be rolled back after their next update. To turn it off, switch off **Update apps that need
admin rights** in Settings > Updates. See `THREAT-MODEL.md`, "Privileged helper".

Organisations:

| Key | Type | Meaning |
| --- | --- | --- |
| `AdminHelperEnabled` | Boolean | `true` keeps the helper on, `false` keeps it off (and removes it). The switch in Settings is locked either way. A value of another type is ignored. |

To approve it without anyone seeing a prompt, add a managed login items payload
(`com.apple.servicemanagement`) with a rule for Team ID `Y9352JY7U8`:

    <dict>
      <key>PayloadType</key><string>com.apple.servicemanagement</string>
      <key>PayloadVersion</key><integer>1</integer>
      <key>PayloadIdentifier</key><string>com.example.patched.login-items</string>
      <key>PayloadUUID</key><string>00000000-0000-0000-0000-000000000000</string>
      <key>Rules</key>
      <array><dict>
        <key>RuleType</key><string>TeamIdentifier</string>
        <key>RuleValue</key><string>Y9352JY7U8</string>
        <key>Comment</key><string>Patched and its admin helper</string>
      </dict></array>
    </dict>

## History

Patched keeps a record of every update run, so you can see what happened while you were away.
The **History** screen in the sidebar lists runs newest first, grouped by day: scheduled runs,
Update All, single app updates and `patched update` on the command line. A scheduled run that
found nothing to install is listed as "Checked 12 apps, all up to date", and one that had to
wait says why. Open a run to see each app's old and new version, the result and the same
message the Updates screen showed. **Failures only** and the app picker narrow the list. The
menu bar menu shows the last run only when something failed (with a warning sign, for example
"Last run: today 03:00, 1 updated, 1 failed") or the run waited and installed nothing, and the
notification after an automatic run opens that run in History.

Some apps install their own update as they quit (Sparkle's "install on quit", for example).
If that happens while Patched is preparing the same update, Patched installs nothing, reopens
the app and records it as updated, with the detail `updated_itself`, on the Updates screen,
in History and from `patched update`. It does this only after checking the copy now in place:
the same bundle ID, a strict code signature from the same Team ID as the app it replaced,
Apple's notarisation assessment, and a version strictly newer than the one installed before.
That check does not include the update feed's Sparkle EdDSA signature or the version Patched
was offered, because Patched did not download that copy. If the copy fails any of these
checks, Patched reports the update as failed, and reopens the app only if what is there
still verifies as the app it had before.

The history stays on your Mac, in `~/Library/Application Support/Patched/history.json`. It is
never sent anywhere. Patched keeps 90 days or the last 500 runs, whichever is smaller, and
Uninstall removes it. **Export CSV…** saves a copy, for all runs or a date range, only when you
click it and only where you choose in the save panel. `patched update --dry-run` is not recorded.
See `THREAT-MODEL.md`, "Update history".


## App catalogue

The **Catalogue** screen lists well-known apps you don't have yet, with what each one is for, and an Install button. Patched
downloads the app from its developer, puts it in `/Applications` (or `~/Applications` if your account can't write there) and from
then on keeps it up to date with the rest. It never replaces anything already there.

Some apps, Microsoft's among them, come only as an installer package. For those Patched's admin helper has to be on, and macOS asks
for an administrator's password each time. The package must be signed by the developer in the list and notarised by Apple.

The list is picked by hand: [`catalogue/install-catalogue.json`](catalogue/install-catalogue.json) in this repository.
For every app it names the bundle ID and the developer's Apple Team ID, read from the real app. That matters because, for an app
you don't have, there is no installed copy to compare a download with. An app is installed only if it is signed by exactly that
developer, has exactly that bundle ID, is notarised by Apple and is the version the developer's feed names. Being on the list isn't
an endorsement. Some apps need their own account or licence, and the description says so.

Nothing is fetched until you open the screen, or until Patched's admin helper updates an app that comes as an installer package,
which may need the list to recognise the package. Patched then makes anonymous requests to `raw.githubusercontent.com` for the list and
its `.sig`, at most once a day, and for each app's icon, once. The list is used only if its signature verifies with the release key
built into Patched, it has not expired and it is not older than one already accepted; each icon must match the digest in the signed
list. **Install** looks up the newest version from Homebrew's public catalogue, the developer's feed or GitHub, then downloads it.

To hide the screen, turn off **Show the app catalogue** in Settings. Organisations set `InstallCatalogueEnabled`. An organisation's
own Self Service list, described next, always replaces it. On a Mac where an organisation installed Patched, the catalogue starts
switched off. See `THREAT-MODEL.md`, "App catalogue".


## Self Service

For organisations: a catalogue of approved apps that people can install for themselves, without
admin rights, into `~/Applications`. When a catalogue is set on a Mac, an **Available** screen
appears in the sidebar. It lists the apps not yet installed, with a search field and a category
filter, and an Install button on each row that can be installed. Installing shows the same
progress, Cancel and result text as Updates. The catalogue is read when the window opens or
Available is shown. An entry that needs admin rights is greyed out with its reason, and an invalid entry says
why it is invalid. With no catalogue, the screen is not shown. Once installed, an app appears in
Updates like any other. `patched catalogue list` shows the catalogue on this Mac and whether each
entry is valid.

The catalogue is a managed preference, `SelfServiceCatalogue` for `im.patched.app`, set by a
configuration profile from your MDM. Only a forced value counts, so a user cannot add to it. It
is an array of dictionaries, at most 500 entries:

| Key | Type | Meaning |
| --- | --- | --- |
| `Name` | String | Required. The name people see, up to 128 bytes of UTF-8 text. |
| `TeamID` | String | Required. The developer's Apple Team ID (ten capital letters or digits). The download must be signed by this team. |
| `SparkleFeedURL` | String | The app's Sparkle appcast, https only, with no user name or password in it. |
| `HomebrewCask` | String | A Homebrew cask token, for example `firefox`. Give exactly one of `SparkleFeedURL` and `HomebrewCask`. |
| `BundleID` | String | Optional, but give it for every entry. The installed app must have exactly this bundle ID. Without it, any app signed and notarised by the entry's Team ID is accepted, and the download must hold exactly one app. `patched catalogue list` warns about entries without one. |
| `Description` | String | Optional, up to 512 bytes of UTF-8 text. |
| `Category` | String | Optional, up to 64 bytes of UTF-8 text, for filtering. |
| `NeedsAdmin` | Boolean | Optional. `true` shows the app greyed out ("needs admin rights") and never installs it. |

Each entry is checked on its own. One with a missing or misspelt key, a value of the wrong type, a
Team ID that is not valid, an `http` feed or a bad cask token is shown as invalid with the reason,
and the rest still work. A value that is not an array, or more than 500 entries, means no catalogue
at all. Nothing is fetched until someone chooses Install. Only zip and dmg downloads are supported;
installer packages are refused. Patched never overwrites anything already in `~/Applications`.

The feed or cask decides which build is offered, and nothing is installed yet to compare it with,
so a feed can offer any build the developer signed and notarised, including an older one. Use
feeds you trust as much as the developer. See `THREAT-MODEL.md`, "Self Service".

A minimal payload, with placeholder UUIDs and a placeholder Team ID to replace:

    <dict>
      <key>PayloadType</key><string>com.apple.ManagedClient.preferences</string>
      <key>PayloadVersion</key><integer>1</integer>
      <key>PayloadIdentifier</key><string>com.example.patched.self-service</string>
      <key>PayloadUUID</key><string>00000000-0000-0000-0000-000000000001</string>
      <key>PayloadContent</key>
      <dict>
        <key>im.patched.app</key>
        <dict>
          <key>Forced</key>
          <array><dict>
            <key>mcx_preference_settings</key>
            <dict>
              <key>SelfServiceCatalogue</key>
              <array>
                <dict>
                  <key>Name</key><string>Example Notes</string>
                  <key>Description</key><string>Shared team notes</string>
                  <key>Category</key><string>Productivity</string>
                  <key>TeamID</key><string>ABCDE12345</string>
                  <key>BundleID</key><string>com.example.notes</string>
                  <key>SparkleFeedURL</key><string>https://example.com/notes/appcast.xml</string>
                </dict>
                <dict>
                  <key>Name</key><string>Example Browser</string>
                  <key>TeamID</key><string>ABCDE12345</string>
                  <key>BundleID</key><string>com.example.browser</string>
                  <key>HomebrewCask</key><string>example-browser</string>
                </dict>
              </array>
            </dict>
          </dict></array>
        </dict>
      </dict>
    </dict>

The payload goes inside a configuration profile (top-level `PayloadType` `Configuration`, with its
own placeholder UUID, for example `00000000-0000-0000-0000-000000000002`). After installing the
profile, run `patched catalogue list` to check it. See `THREAT-MODEL.md`, "Self Service".

## Install a release

Releases are for Apple silicon. They are signed with my Developer ID
Application certificate (Team ID `Y9352JY7U8`), notarised by Apple and stapled.

The easiest install is the disk image: download `Patched-<version>.dmg` from
[GitHub Releases](https://github.com/birdseeed/patched/releases), open it and drag
Patched to Applications. Check its SHA-256 against the one in the release notes
first if you like (`shasum -a 256 Patched-<version>.dmg`).

With Homebrew:

```sh
brew trust birdseeed/patched
brew install --cask birdseeed/patched/patched
```

Homebrew only loads casks from taps you have chosen to trust, so the first command is needed once.

To put Patched on Macs you manage with an MDM, see
[Patched for organisations](docs/organisations/README.md).

The ZIP is still there for manual installs, and it is what Patched uses to update
itself: download it, check its SHA-256 (`shasum -a 256 Patched-<version>.zip`), extract
it, then move the included Patched app to your Applications folder. Either way it
opens without any Gatekeeper prompt beyond the usual "downloaded from the internet"
question.

Each release also has a `Patched-<version>.zip.sig` file: the Ed25519 signature
Patched checks before it updates itself, made with my release key. Patched also requires its own updates to be signed by Team ID `Y9352JY7U8` and
notarised, so a release needs both the release key and the Developer ID. Patched
never updates itself from the disk image.

## Check that a release matches this source

Releases are built and signed on my Mac, so by themselves they ask you to trust
that I built them from the code published here. You don't have to: the same source
builds the same app, so anyone can rebuild a release and compare.

GitHub does this for each release. [A public workflow](.github/workflows/check-release.yml)
builds the tagged source on GitHub's own machine, compares it with the published
files, and signs a statement if they match. With the
[GitHub CLI](https://cli.github.com), check a file you downloaded against it:

```sh
gh attestation verify Patched-<version>.dmg --repo birdseeed/patched \
  --signer-workflow birdseeed/patched/.github/workflows/check-release.yml \
  --predicate-type https://patched.im/attestations/matches-source/v1
```

To trust neither me nor GitHub's build, do the same check on your own Mac. It needs
Apple silicon and the Xcode version in
[`packaging/xcode-version.txt`](packaging/xcode-version.txt), at
`/Applications/Xcode.app` (another version, or another place, builds a slightly
different app):

```sh
/bin/bash scripts/check-release.sh <version>
```

It downloads the release, builds the source in a temporary folder and compares every
file. It sets aside only what my certificate and Apple add: the code signature (its
entitlements and options must still match), the notarisation ticket, and the build
number and Team ID in `Info.plist`. A match shows the download came from this code.
It doesn't show that the code is free of mistakes.

## Uninstall

Dragging Patched to the Trash leaves its data behind on purpose. The most important
part is the rollback backups: the previous version of each app Patched has updated,
which can add up to several gigabytes and may be the only copy of that version.

The easiest way is **Uninstall Patched…** in Patched's Settings. It turns off
Open at login, removes Patched's data, moves Patched to the Trash and quits. It asks
whether to keep the backups (they stay in
`~/Library/Application Support/Patched/Updater/backups`, so a reinstalled Patched can
still roll back) or delete them. The command line does the same:

```sh
patched uninstall --dry-run        # list everything, change nothing
patched uninstall                  # keeps rollback backups
patched uninstall --delete-backups
```

It also takes `--keep-logs`, `--keep-app` (data only) and `--yes` for scripts. Both
refuse, and change nothing, while an update is unfinished: run `patched recover` first.
For a Homebrew install they remove the data but leave the app to
`brew uninstall --cask patched` and `brew untap birdseeed/patched`. If you have made
one of Patched's folders a symbolic link, uninstall refuses rather than follow it:
remove the link yourself.

To uninstall by hand, or if Patched is already gone:

1. If you can still open Patched or run its command-line tool, finish anything
   interrupted first:

   ```sh
   /Applications/Patched.app/Contents/Helpers/patched recover
   /Applications/Patched.app/Contents/Helpers/patched backups
   ```

   To keep the backups, copy `~/Library/Application Support/Patched/Updater/backups`
   somewhere safe.

2. In Patched's Settings, turn off **Open Patched when I log in**, then quit Patched.
   If it is still listed in System Settings > General > Login Items, remove it there.

3. Move Patched to the Trash. If you installed it with Homebrew, run
   `brew uninstall --cask patched` and `brew untap birdseeed/patched` instead
   (`brew uninstall --zap --cask patched` also deletes all of Patched's data,
   backups included, so it replaces step 4).

4. Delete Patched's data:

   ```sh
   rm -rf ~/Library/Application\ Support/Patched ~/Library/Application\ Support/mac-updater
   rm -f ~/Library/Application\ Support/.patched-state-migration.json \
         ~/Library/Application\ Support/.patched-state-migration.lock \
         ~/Library/Application\ Support/.patched-state-migration.lease
   rm -rf ~/Library/Caches/Patched ~/Library/Caches/mac-updater ~/Library/Logs/Patched
   defaults delete im.patched.app 2>/dev/null || true
   launchctl bootout "gui/$(id -u)/im.patched.check" 2>/dev/null || true
   rm -f ~/Library/LaunchAgents/im.patched.check.plist
   ```

   The last two lines only matter if you set up the optional scheduled check.

5. If `/Applications` or `~/Applications` has a hidden folder named
   `.patched-self-update-…` or `.mac-updater-…` (press Shift-Command-. in Finder to
   show hidden files), delete it only if it holds no app you still need: a
   self-update folder that contains Patched may be the previous version.

Patched installs no keychain item. Its one background item is the admin helper, which lives
inside Patched.app: switch off **Update apps that need admin rights** in Settings > Updates
before you delete the app, or remove Patched later in System Settings > General > Login Items.
An administrator can then delete the helper's working folder, `/Library/Application Support/Patched`. If your organisation manages
Patched with a configuration profile, leave that profile to them.

## Command-line interface

The command is `patched`. The supported command shapes are:

```text
patched check [--json] [--app <path>] [--explain <app path | bundle ID>]
patched update <app path | bundle ID> [--quit] [--dry-run] [--json]
patched update --all [--quit] [--dry-run] [--json]
patched rollback <app path | bundle ID> [--quit] [--json]
patched recover [--quit]
patched backups
patched catalogue list
patched status [--json]
```

`check` is read-only. `catalogue list` shows the Self Service catalogue set on this Mac
and whether each entry is valid. `status` shows the apps your organisation holds or pins and
the last status report, if it asks for one. `--dry-run` downloads and verifies an update in a staging
folder, then cleans it up without installing. `--quit` asks a running app to
quit; it is not force-killed. `rollback` also skips the version it removed, if the app is
offered it again (see **Skip Version** above). The command line does not use the admin helper: it
refuses to replace apps that require administrator privileges. Update those from the
app with the helper on, or with the app's own updater. A `.pkg` update
is verified (hash, the installed app's Developer ID Installer Team ID and
notarisation) and then opened in Apple's Installer, where you finish it with
your own password. Roll back isn't supported after a `.pkg` update, because a
package can install more than the app. Set `PATCHED_ENABLE_PKG_UPDATES=0` to
turn `.pkg` updates off.

Some apps end up owned by the system rather than by you, for example Google Chrome
after it offers to update for all users, or an app installed by your organisation.
With the admin helper on (see "Apps owned by the system"), Patched updates them like any
other app, with no password. With it off, Patched can't replace them as you, so their row
says **Needs admin**. For a few of them the
developer publishes a signed installer package (today only Google Chrome). Their row
then has an **Update…** button instead: Patched downloads the developer's package,
checks it like any other `.pkg` (the installed app's Team ID, notarised) and checks
that it contains the version on offer or newer, then opens Apple's Installer, which
asks for your password. This happens only when you click that one app's Update… (or
type `patched update <app>`), never in Update All, automatic updates or a
notification, and `patched check` says when it is available. For any other app that
needs admin, the row explains the one-time fix: replace the app once with a copy
downloaded from its developer, and Patched can update it without a password from
then on.

## What update verification checks

For an update, Patched uses the installed app's signed Team ID as its identity
pin. It requires HTTPS, including redirects, streams downloads into a private
folder, applies a size limit, and checks available feed length and SHA-256 or
SHA-512 hashes. When an installed app supplies a Sparkle EdDSA public key, the
download must also have a valid EdDSA signature. If the developer has changed
keys, Patched follows Sparkle's rule: the new app must be signed by the same
Developer ID team and notarised, and the download must verify against the key the
new app carries.

The candidate app must have the same bundle ID, contain no symlinks escaping the
app, pass strict code-signature checks, use the pinned Team ID, pass Apple's
notarisation assessment, and have the offered version newer than the installed
version. After replacement, Patched checks the installed app again. It keeps a
backup, supports rollback, and records a journal for crash recovery. Rollback
applies the same signature, Team ID, and notarisation checks before restoring a
backup. Checks fail closed when a safe state cannot be established. One case is
reported as an update without these download checks: an app that installed its
own update while Patched was preparing the same one (see History). That copy is
checked for the same bundle ID, the pinned Team ID, notarisation and a strictly
newer version, but not for the feed's EdDSA signature or the offered version.

These checks do not protect against malware already running as your user, or a
developer's compromised signing key or update server. A valid update signed by
the expected Team ID can still be malicious.

## Support

Patched is free, so there is no paid support. If you find a problem, see [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).
Chat with us in #patched on the [MacAdmins Slack](https://macadmins.org).
If Patched saves you time, you can [buy me a coffee](https://buymeacoffee.com/andybridson).
Donations help pay for the Apple Developer membership that signs and notarises releases.
