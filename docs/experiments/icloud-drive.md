# How iCloud Drive behaves, and what openDMS does about it

Research on 2026-12-31. The development VM is not signed in to iCloud, so nothing here was
measured by this project. Every point names how good its source is.

## What is known

| Behavior | Source | What openDMS does |
|---|---|---|
| Devices learn of changes through push notifications. These are "best-effort and can be lost", and a device catches up when it is online again | Apple's engineers about CloudKit, 2018 [1] | An event only starts a scan. Scans also run at launch, after wake and every 10 minutes |
| A file can be on the Mac with its name only. Reading it, or a path below a folder like that, starts a download | Apple [2] | Checks the `SF_DATALESS` flag and switches automatic downloads off while it looks, reads and moves. Apple describes both ways |
| With downloads switched off, access fails with `EDEADLK` | Apple [2] | Treats it as "not on this Mac yet", requests the download and tries again later |
| A program that reads the names in a folder that is only in iCloud makes the system load this one level. What is inside stays without content | Apple's `FileProvider` headers in the macOS 27 SDK | Loads missing folders this way, and only these: reads their names with downloads switched on for that one thread. Does it only if a file or folder has to be searched, and not for hidden folders |
| A file keeps its file ID when its content is removed and downloaded again | Mac specialist, confirmed by one reader, not promised by Apple [3] | Recognizes files by ID first, then by size and checksum |
| A move on the same volume keeps the file ID | Same specialist [4] | Same |
| If two files get the same name, iCloud's server may rename the newer one | Apple's engineers, 2018 [1] | Never replaces a file. Finds a renamed file by its ID |
| Sync can stop after sleep, with files left waiting for upload | Reports from users, cause unconfirmed [5] | Cannot repair it. Shows "waiting for iCloud" for files that are visible but not downloaded. It cannot see files that never reach the Mac |

## What no source answers

- **Does a file event arrive when a download is finished?** openDMS must not depend on it:
  the scanner looks at waiting files itself (plan, Task 14).
- **Does moving a file without its content download it?** One project reports that such a
  file stays online-only when it is moved to iCloud's own trash [6]. Nothing covers other
  folders. openDMS moves only files that are on the Mac.
- **Does a download fill the visible file step by step?** openDMS waits until the flag is
  gone, size and date have not changed for 5 seconds, and the file opens.
- **How much does `startDownloadingUbiquitousItem` load for a folder?** Its description names
  files and folders, but not whether everything inside comes along. openDMS does not use it
  for folders.
- **Does reading the names of a folder without its content work in iCloud Drive as the
  headers say?** The VM has no such folder, so only the setting of the thread is tested. If
  it does not work, such a folder stays "not checked" until the user opens it in Finder. How
  long it takes, and whether it waits or fails without internet, is unknown as well. openDMS
  waits in threads of its own, for 4 folders at a time.
- **How long does a scan take from the iPhone to the Mac?** Apple promises no time.

## Why the VM cannot imitate iCloud completely

Files without content can only be made by a file provider such as iCloud Drive. Two
projects tried their own: macOS did not register an ad hoc signed extension [7], and
otherwise a person has to enable it in System Settings [8]. Neither tried a self-signed
certificate like ours, and it was not tried here.
An iCloud account in the VM is not an option, because real documents must not get there.

## Sources

1. [CloudKit: Structured Storage for Mobile Applications](https://www.vldb.org/pvldb/vol11/p540-shraer.pdf), sections 3.1 and 7
2. [TN3150: Getting ready for dataless files](https://developer.apple.com/documentation/technotes/tn3150-getting-ready-for-data-less-files)
3. [How iCloud Drive works in macOS Sonoma](https://eclecticlight.co/2024/03/18/how-icloud-drive-works-in-macos-sonoma/), with comments
4. [iCloud Drive in Sonoma: Clones, sparse files, versions and more](https://eclecticlight.co/2024/03/07/icloud-drive-in-sonoma-clones-sparse-files-versions-and-more/)
5. [iCloud Drive stops syncing after sleep](https://pcglance.com/icloud-drive-stops-syncing-after-sleep-macos-tahoe/)
6. [Cmdr, pull request 2092](https://github.com/getcmdr/cmdr/pull/2092)
7. [Cloudy, pull request 14](https://github.com/luks3r/cloudy/pull/14)
8. [Vaulthalla, issue 2](https://github.com/valkyrianlabs/vaulthalla-desktop/issues/2)
