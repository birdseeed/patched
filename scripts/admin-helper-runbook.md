# Admin helper runbook

The privileged helper (THREAT-MODEL.md, "Privileged helper") needs a Developer ID signed build in
/Applications, so its daemon, XPC requirement and SMAppService registration are checked here by
hand, on a Mac or a macOS VM you can throw away. Everything else is in `HelperChecks.swift`.

## 0. Build and install a signed copy

    SIGNING_IDENTITY="Developer ID Application: Andrew Bridson (Y9352JY7U8)" RELEASE_TEAM_ID=Y9352JY7U8 \
        ./scripts/build-app.sh --output-dir /tmp/patched-helper-test
    codesign -dv --verbose=2 /tmp/patched-helper-test/Patched.app/Contents/MacOS/PatchedHelper 2>&1 | grep -E 'Identifier|TeamIdentifier|flags'
    ditto /tmp/patched-helper-test/Patched.app /Applications/Patched.app

Expect `Identifier=im.patched.helper`, `TeamIdentifier=Y9352JY7U8` and `flags=0x10000(runtime)`.
macOS needs the helper notarised only for Gatekeeper on a downloaded copy; a locally built copy
registers and runs without it.

## 1. Registration and approval

1. Open Patched. Expect macOS's "Background item added" notice, and the **Turn On…** banner on Updates.
2. `sfltool dumpbtm | grep -A8 im.patched.helper` shows it registered and disabled.
3. Choose **Turn On…**, switch Patched on in Login Items, enter the admin password.
4. Back in Patched: the banner is gone; Settings > Updates says "On".

## 2. A root-owned app updates with no prompt

Use an app that is root-owned and out of date (Google Drive from Google's website is one; or
install an older notarised app with `sudo ditto` and `sudo chown -R root:wheel`).

1. Check Again. The row has a plain **Update** button (no "Needs admin").
2. Update it. No password prompt, no Installer window. The row then says up to date.
3. `ls -ld "/Applications/<App>.app"` keeps the original owner (root).
4. `log show --last 5m --predicate 'process == "PatchedHelper"'` shows the helper started and exited
   about a minute later (`launchctl print system/im.patched.helper` then shows it not running).

## 3. Refusals (each must change nothing in /Applications)

- Another program cannot use it: from Terminal, a small Swift script that connects to the Mach
  service `im.patched.helper` with `.privileged` gets its connection invalidated (the requirement
  is checked on the audit token).
- Turning the switch off in Settings removes it: `sfltool dumpbtm` no longer lists it, and the
  root-owned row says "Needs admin rights" again.
- Turning it off in Login Items: Patched does not turn it back on; Settings says "Almost on".
- Managed `AdminHelperEnabled` false (`sudo defaults write "/Library/Managed Preferences/im.patched.app" AdminHelperEnabled -bool false`,
  for testing only): the switch is locked off and the helper is removed at the next launch.

## 4. Rolling back

After section 2, on the app the helper just updated:

1. Choose **Roll back**. macOS asks for an administrator's password, naming the app and version. Cancel:
   nothing changes, and the app reopens if it was open.
2. Roll back again and approve. The old version is there, still owned by root, and the row offers to
   roll "back" to the newer one, which needs no password.
3. Update again, then replace the app by hand with another version. Roll back is refused and nothing
   changes.
4. As a standard user, the prompt wants an administrator's name as well as a password.

## 5. Uninstalling

Use an app you can spare that is root-owned and has been opened at least once, so that macOS protects it (App Management).
An iPhone or iPad app from the App Store is worth a try too.

1. Applications > **Uninstall…**. The question says macOS will ask for a password. Cancel the password: the app stays, and
   stays open if it was open.
2. Uninstall again and approve. The app is in your Bin, owned by you, and its row is gone. Drag it back: it opens.
3. `sudo ls "/Library/Application Support/Patched/Helper"` shows no folder left with an app in it, after each kind of app.
4. As a standard user, Patched says the app can only be uninstalled from an administrator's account.
5. If it fails, the exact reason is in the log:
   `/usr/bin/log show --last 10m --predicate 'subsystem == "im.patched.app" AND category == "uninstall"'`.

## 6. Clean up

Switch the helper off in Settings (or uninstall Patched), then
`sudo rm -rf "/Library/Application Support/Patched/Helper"`.
