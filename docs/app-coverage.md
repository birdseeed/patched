# How many apps Patched covers

**More than 1,600 apps**, worked out on 25 December 2026 for Patched 0.7.0. The same figure is on
[patched.im](https://patched.im/faq#how-many-apps).

## What it counts

An app counts once when all of these hold on an Apple silicon Mac:

- It is on [Homebrew's public cask list](https://formulae.brew.sh/cask/), not withdrawn, and not another edition of an app
  already there (the beta of Firefox, for example).
- Patched's own matching code ties the entry to the app with certainty: the app's file name and a bundle ID the entry
  declares, or an entry in Patched's signed catalogue.
- The entry gives a version number and a download that is a zip, a disk image or an installer package.

Apps that are only on Patched's own signed lists are added to that. The count on 25 December was **2,699**: 2,696 from
Homebrew's list and 3 only on Patched's.

## Why the published figure is lower

A match on paper doesn't prove that an update works, so 100 of the 2,696 were picked at random and tested with real
downloads. For each one, a copy of the app had its version lowered, and Patched had to offer the update, download it and
pass every check it makes before installing (`patched update --dry-run`).

| Result | Apps |
| --- | --- |
| Passed every check | 72 |
| Failed | 26 |
| Offered, but not fully tested (an installer package, which has no dry run) | 1 |
| Could not be downloaded | 1 |

The failures:

| Cause | Apps |
| --- | --- |
| The app's own update feed is broken or unusable | 7 |
| The app only accepts updates signed by its developer, and the source found isn't | 6 |
| The feed names a file that is missing or different | 4 |
| The disk image shows a licence first | 3 |
| The match isn't certain enough for Patched to install it | 2 |
| Homebrew numbers versions differently from the app | 2 |
| The app has no short version number | 2 |

Every app's result is in [app-coverage-sample.csv](app-coverage-sample.csv). Counting only the 72, the 95% lower limit
(Wilson) is 62.5% of the list, about 1,685 apps. That is rounded down to 1,600.

## What it leaves out

- Apps updated from their developer's own Sparkle or Electron feed that aren't on Homebrew's list. Nobody publishes a
  list of those, so they can't be counted.
- Apps whose match Patched can't confirm, and downloads whose format isn't known before downloading (Visual Studio Code).
- Entries that are only an installer package and aren't in the signed catalogue (Zoom).
- App Store apps. Patched lists their updates, but the App Store installs them.

## Working it out again

```sh
curl -fsSLo cask.json https://formulae.brew.sh/api/cask.json
swift run patched-coverage cask.json --sample 100 --seed 20261225 > report.json
```

The count changes as Homebrew's list does. `scripts/check-app-coverage.sh` then tests the sample. Run it only on a spare
Mac or a virtual machine, because it downloads and unpacks other developers' software. Change the published figure only
after testing a new sample with the release it describes, and change it here and on the website together.
