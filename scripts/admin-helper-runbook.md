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

## 4. Clean up

Switch the helper off in Settings (or uninstall Patched), then
`sudo rm -rf "/Library/Application Support/Patched/Helper"`.
