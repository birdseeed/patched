# Patched for organisations

How to put Patched on Macs you manage with Jamf Pro, Microsoft Intune or another MDM, so that it
opens by itself, updates apps on a schedule you choose and never asks anyone for a password.

It is the same Patched everyone else uses. There is no server and no account: your MDM installs
the app and two profiles. Patched itself sends no reports to anyone. If you want to see how up to
date your Macs are, it can write a [status report](#reporting) that your own MDM collects.

You need Macs with Apple silicon running macOS 13 or later, enrolled in an MDM. macOS accepts the
permissions profile only from an MDM, so opening that file by hand on a Mac does not work.

## What is in this folder

| File | What it does |
| --- | --- |
| [patched-permissions.mobileconfig](patched-permissions.mobileconfig) | Approves the admin helper, lets Patched update other apps, allows its notifications and opens it at login. Use it as it is. |
| [patched-settings.mobileconfig](patched-settings.mobileconfig) | How and when Patched updates apps. Change the values to suit you. |
| [patched-self-service.mobileconfig](patched-self-service.mobileconfig) | Optional: apps people can install for themselves. Replace the example with your own list. |
| [patched-jamf-schema.json](patched-jamf-schema.json) | The same settings as a form in Jamf Pro, instead of the settings and Self Service profiles. |
| [patched-status.sh](patched-status.sh) | Optional: a script for your MDM that reads each Mac's status report. |

Send the profiles before the app, so Patched already has its settings and permissions the first
time it opens.

## The settings

All of them belong to the preference domain `im.patched.app`. Anything you set is locked for the
people using the Mac, and Settings says so. Leave a key out and people choose for themselves.

| Key | Type | In the sample | What it does |
| --- | --- | --- | --- |
| `AutomaticUpdatesEnabled` | Boolean | `true` | Installs app updates once a day. |
| `AutomaticUpdatesTime` | String, `HH:mm` | `12:30` | When the daily run happens. If the Mac was asleep, it runs within 6 hours of this time, on the same day. Patched does not wake a Mac, so choose a time when Macs are in use. |
| `AppUpdateWaitDays` | Integer, 0 to 30 | `3` | Days to wait after Patched first sees a new version, so a bad release can be withdrawn first. Known security fixes don't wait. |
| `AllowSkippingVersions` | Boolean | `true` | Lets people skip one version of an app until the next one. `false` removes the choice, and versions already skipped are offered again. |
| `AppPolicies` | Array | Empty | Apps to hold where they are or pin to a highest version. See [Holding or pinning an app](#holding-or-pinning-an-app). |
| `OpenAppDeferrals` | Integer, 0 to 10 | `3` | How many times someone can put off an update to an app they have open. After that Patched counts down, asks the app to quit, updates it and reopens it. It never force quits. `0` skips open apps. |
| `OpenAppCountdownMinutes` | Integer, 1 to 60 | `10` | Length of that countdown. |
| `AdminHelperEnabled` | Boolean | `true` | Lets Patched update apps owned by the system, which is how most MDMs install them, for people who are not administrators. |
| `HomebrewRecords` | Boolean | `true` | After updating an app that was installed with Homebrew, Patched tells Homebrew, so it doesn't offer the same update again. |
| `HomebrewPackages` | Boolean | `false` | Lists updates for Homebrew's command-line packages. Patched can't check a developer's signature on those, and never updates them automatically. |
| `AutomaticSelfUpdatesEnabled` | Boolean | `true` | Updates Patched itself. It has no effect on a copy your MDM installed; see [Updating Patched](#updating-patched). |
| `StatusReport` | Boolean | `true` | Writes a file on each Mac listing the apps that need updates. See [Reporting](#reporting). |
| `setupCompleted` | Boolean | `true` | Skips the setup steps Patched shows the first time it opens. |
| `InstallCatalogueEnabled` | Boolean | `false` | Shows Patched's own catalogue of well-known apps that people can install. Your `SelfServiceCatalogue` replaces it when you set one. Without this key it is off on a Mac where you install Patched, but people can turn it on. |
| `SelfServiceCatalogue` | Array | Firefox | The apps offered on the Available screen. Each entry is described under "Self Service" in the [main README](../../README.md). |

**Rolling updates out in stages.** Make a copy of the settings profile for each group of Macs with
a different `AppUpdateWaitDays`, for example 0 for IT, 3 for a pilot group and 7 for everyone else.
Give each copy its own `PayloadIdentifier` and `PayloadUUID` values (`uuidgen` makes one), and make
sure each Mac gets only one copy.

## Holding or pinning an app

`AppPolicies` is a list with one entry for each app you want to control:

```xml
<key>AppPolicies</key>
<array>
  <dict>
    <key>BundleID</key><string>com.example.editor</string>
    <key>Action</key><string>pin</string>
    <key>MaxVersion</key><string>15</string>
    <key>Reason</key><string>Our plug-ins don't work with version 16 yet.</string>
  </dict>
  <dict>
    <key>BundleID</key><string>com.example.scanner</string>
    <key>Action</key><string>hold</string>
  </dict>
</array>
```

| Key | What it does |
| --- | --- |
| `BundleID` | Which app. |
| `Action` | `hold` stops Patched updating the app at all. `pin` lets it update as far as `MaxVersion`. |
| `MaxVersion` | For `pin` only. `15` allows every 15.x and stops at 16. `15.2` allows every 15.2.x and stops at 15.3. |
| `Reason` | Optional. Shown beside the app, so people know why. |

- A hold or pin stops **every** way of updating the app with Patched, including Update All, the
  daily run and the `patched` command. People can't override it.
- **It stops security fixes too.** Check your list now and then, and take entries out when you no
  longer need them.
- It controls Patched only. An app can still update itself, and the App Store can still update its
  own apps.
- A pin also stops a first install from Self Service above that version. A hold doesn't.
- If something is wrong with an entry but its `BundleID` can be read, Patched holds that app. If the
  whole list can't be read, the daily run stops until it is fixed and Patched quits no open app by
  itself, but people can still update apps themselves.
- It has no effect on Patched itself. Use `AutomaticSelfUpdatesEnabled` for that.

## Reporting

With `StatusReport` on, Patched writes `status-report.json` in the person's
`~/Library/Application Support/Patched` folder after each check and update in the app. The `patched`
command doesn't change it. Your MDM reads it
with [patched-status.sh](patched-status.sh). Nothing leaves the Mac any other way, and Settings
tells the people using the Mac that you can see which of their apps need updates.

The report has the number of apps checked, waiting, held, skipped and failed, the last check and the last
run, and any problem with your `AppPolicies`. It names only the apps with an update outstanding, not
everything installed, and holds no file paths.

Open the script, set `FIELD` to the value you want and `MDM` to `jamf` or `intune`, and add one copy
for each value:

| `FIELD` | Prints | Data type |
| --- | --- | --- |
| `summary` | `3 outstanding, 1 security, 1 held, last checked 2026-12-25 10:30:00 UTC` | String |
| `outstanding` | Apps with an update that isn't installed | Integer |
| `security` | How many of those are known security fixes | Integer |
| `oldest-days` | Days since the longest outstanding one was first seen | Integer |
| `last-check` | When Patched last checked, in UTC | Date |

- **Jamf Pro:** Settings > Computer Management > Extension Attributes, choose **New**, set the input
  type to **Script** and paste it in. You can then build a smart group on the result, for example
  Macs with more than 0 security fixes outstanding.
- **Microsoft Intune:** Devices > macOS > Custom attributes, add the script and choose the data type
  from the table.

Before you rely on it:

- The report is as fresh as Patched's last check. If someone hasn't opened Patched, there is no
  report: `summary` says `No report` and the other values are blank. Use `last-check` to find Macs
  that have gone quiet.
- The file belongs to the person using the Mac, who could change it. Treat it as information, not
  as proof for an audit.
- On a Mac several people use, the script reads the newest report.
- `patched status` shows the same information on the Mac, and `patched status --json` prints the
  report itself.

## The app

Take either from the [latest release](https://github.com/birdseeed/patched/releases/latest). Both
hold the same notarised app.

- **`Patched-<version>.dmg`** is in every release.
- **`Patched-<version>.pkg`** is in a release when its notes say so. Your MDM needs it only where it
  takes packages alone, such as a Jamf Pro PreStage enrolment. Its package identifier is
  `im.patched.app.pkg`, and it runs no scripts.

## Jamf Pro

1. **Permissions.** Go to Computers > Configuration Profiles, choose **Upload** and pick
   `patched-permissions.mobileconfig`. Scope it to your Macs.
2. **Settings.** Upload `patched-settings.mobileconfig` in the same way. Or, to fill in a form
   instead, make a new profile, open Application & Custom Settings > External Applications, choose
   **Add**, set the source to **Custom Schema**, enter `im.patched.app` as the preference domain,
   choose **Add Schema** and paste in `patched-jamf-schema.json`. Use one or the other, not both.
3. **The app.** Upload the disk image or the package under Settings > Packages, then install it with
   a policy.

## Microsoft Intune

1. **Permissions and settings.** Go to Devices > macOS > Configuration, create a policy with the
   **Templates** profile type and the **Custom** template, choose the **device channel** and upload
   `patched-permissions.mobileconfig`. Do the same again for `patched-settings.mobileconfig`.
   Assign both to your Macs.
2. **The app.** Go to Apps > macOS and add a **macOS app (DMG)** with the disk image, or a **macOS
   app (PKG)** with the package. The included app is `im.patched.app` with the version you
   downloaded. Set **Ignore app version** to **No**, so Macs with an older version get the new one.

## Other MDMs

Any MDM that can send a custom configuration profile and install a disk image or a package works
the same way: upload the two profiles, then the app.

## Opening it for the first time

The permissions profile opens Patched at each login, so it starts the next time someone logs in.
To start it straight after installing, run this as root from a policy or an Intune shell script:

```sh
#!/bin/sh
user=$(/usr/bin/stat -f %Su /dev/console)
[ "$user" = root ] && exit 0
/bin/launchctl asuser "$(/usr/bin/id -u "$user")" /usr/bin/sudo -u "$user" /usr/bin/open -g /Applications/Patched.app
```

## Updating Patched

People can't replace an app your MDM installed, so on those Macs Patched does not look for new
versions of itself or tell anyone about them. Settings says that whoever manages the Mac installs
them. When a [new release](https://github.com/birdseeed/patched/releases) comes out, upload it to
your MDM as you did the first one. A running Patched changes to the new version the next time it
opens.

This applies when Patched.app belongs to another user, such as root, and has at least one of the
settings above. So send a settings profile even if you only want the defaults; without one, Patched
shows people that a new version is out.

## Checking a Mac

- System Settings > General > Device Management lists both profiles.
- In Patched, Settings > Updates shows "Set by your organisation" beside each setting you manage,
  and "On" for apps owned by the system.
- `/Applications/Patched.app/Contents/Helpers/patched catalogue list` checks the Self Service list
  and explains anything wrong with an entry.
- `/Applications/Patched.app/Contents/Helpers/patched status` does the same for the apps you hold or
  pin, and shows the status report.

## If Patched's Team ID ever changes

Patched is signed with Team ID `Y9352JY7U8`, and the permissions profile names it in three places.
If that ever changes, the release notes will say so ahead of time and this folder will have a new
permissions profile. Send that profile before the new app.

## What has been tested

The profiles, the form, the script and this guide are checked against the app's own code for every release.
They have not yet been tried in a live Jamf Pro or Intune account. If something here doesn't match
what you see, please [open an issue](https://github.com/birdseeed/patched/issues).
