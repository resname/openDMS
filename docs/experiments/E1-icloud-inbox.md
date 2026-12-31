# E1: Does the Mac notice every scan in iCloud Drive?

## What it is for

openDMS will watch a folder in iCloud Drive for new scans. This test shows
whether it notices every scan in time and never reads a half-finished file. It
uses a small test app called Probe. Probe only looks at the folder you choose. It
cannot move, rename, change or delete anything in it.

**Time:** about 45 minutes, mostly waiting.

## What you need

- The Mac and the iPhone, signed in to the same Apple Account, with iCloud Drive on
- `Probe-1.zip`, which contains the app and `large-sample.pdf` (60 MB)
- 19 harmless scans or photos. **Do not use real documents.** A scan of an empty
  page or a photo of a table is fine.

Button names in macOS and iOS may differ a little on your devices.

## Prepare

1. Copy `Probe-1.zip` to the Mac and double-click it. A folder `Probe-1` appears.
2. Drag `Probe.app` from that folder into the Applications folder.
3. Send `large-sample.pdf` to the iPhone with AirDrop, so it is ready for later.
   Save it under **On My iPhone**, not in iCloud Drive.
4. In Finder, open iCloud Drive and create a new, empty folder `Probe Test`.
5. Open Probe in the Applications folder. macOS says that it cannot check the app.
   Click **Done**. If the message also offers **Move to Trash**, do not click that.
6. Open System Settings → **Privacy & Security**, scroll down to the message about
   Probe and click **Open Anyway**. Confirm with your password or Touch ID.
7. Probe opens and shows **Probe version 1** on blue and **No folder chosen yet**.
   Click **Choose Folder…**, select `Probe Test` and click **Choose**.
8. Check the line below the version: **Access granted (folder is in iCloud
   Drive)**. If it says **folder is NOT in iCloud Drive**, choose the right folder.

Choose the folder before you save the first scan. Files that are already in it are
not counted.

## Save 20 files from the iPhone

Save every file into `Probe Test` in iCloud Drive: scan directly in the Files app
(open the folder, tap **…**, then **Scan Documents**), or share a photo and tap
**Save to Files**. Leave the Probe window open unless a step says otherwise.
Closing the window also quits Probe.

9. **5 one at a time.** Save one, wait until Probe lists it as `seen`, then save
   the next.
10. **5 in one go.** Select 5 photos, share them together and save them. Wait until
    all of them are listed as `ready` before you go on.
11. **3 with the Mac asleep.** On the Mac, choose Apple menu → **Sleep** and wait
    one minute. Save 3 files on the iPhone. Wait two minutes, then wake the Mac
    and log in. Wait until all 3 are listed as `ready`.
12. **3 with Probe closed.** Choose Probe → **Quit Probe**. Save 3 files on the
    iPhone and wait two minutes. Open Probe again. It shows **Access restored**
    and keeps all earlier results. Wait until all 3 are listed as `ready`.
13. **1 large file.** In the Files app, copy `large-sample.pdf` into `Probe Test`.
    The upload can take several minutes. Wait until Probe lists the file as `ready`
    before you go on. Otherwise airplane mode would interrupt the upload.
14. **3 without a connection.** Switch on airplane mode on the iPhone and make
    sure Wi-Fi is off too. Save 3 files. Wait two minutes, then switch airplane
    mode off again.

## Finish

15. Wait until all files are listed as `ready`, then another 15 minutes. Leave
    Probe open and the Mac awake. Probe reads every file again after 1 and 10
    minutes. While it is not done, it shows **Not finished yet** in orange.
16. When the orange line is gone, click **Save Log**. Finder shows the saved file.
17. Click **Copy Summary**.

Do not click **Start New Run…**. It is only for repeating the whole test.

## What to send back

- The summary: paste it into the session. It is one line that starts with `SUMMARY`.
- Anything that looked odd, for example a file that never appeared.
- Also send the saved log if the summary does not say all of this: `files seen 20`,
  `files ready 20`, `ready within 2 min including download 20`,
  `incomplete reads 0`, and in `first seen by` at least 1 for both launch and wake.
  The log contains no file names and no content, only times, sizes and file types.

## Clean up

Nothing yet. Keep the app and the folder `Probe Test` with its files for
[E5](E5-folder-access.md).

## How to read the summary

This part is for whoever evaluates the result.

**What Probe can and cannot measure.** Probe looks at the folder every second,
separately from the four triggers (`launch`, `wake`, `event`, `timer`). *Arrival* is
the last of these looks that did **not** show the file, so waiting times are at most
about a second too long. Arrival means that the file's name is visible on this Mac,
possibly without its content. How long iCloud took from the iPhone to the Mac cannot
be seen. Only a trigger can make a file `seen`; the look every second cannot, so it
does not hide a trigger that failed.

**Which time counts.** All durations count only time in which the Mac was awake and
Probe was open. For a file that arrived during sleep or while Probe was closed, the
clock therefore starts at wake or launch. If a file waited unnoticed before the Mac
went to sleep, that time counts too.

| Number | Meaning |
|---|---|
| files seen | Discovered by a trigger. Files from before the run are not included |
| files ready | On the Mac, unchanged for 5 seconds, opens as PDF or image, and read once |
| **ready within 2 min including download** | Files that were ready at most 2 minutes after arriving, waking or launching. **This is the pass criterion** |
| ready within 2 min without download | The same without the time in which the content was missing on the Mac. It only explains a missed criterion |
| incomplete reads | A later read of the same file gave a different checksum |
| longest arrival to first seen | For files that arrived while Probe was watching |
| longest launch or wake to first seen | For files that arrived before the launch or wake |
| longest first seen to ready | Includes iCloud's download |
| longest iCloud download | How long the content of a seen file was missing on the Mac. This includes the moment until Probe asked for the download; the log shows when that was |
| longest local check | The rest of the time from seen to ready. At least 5 seconds by design |
| first seen by | The trigger that found the file. `timer` is the 10-minute scan: it means that the file event was missed |
| rehash still due | Above 0: the log was saved too early |
| rehash not possible | The file was removed or replaced before the check |
| arrived but not seen yet | In the folder, but no trigger has found it |
| waiting for download, on the Mac but not ready | Seen, but not ready yet |
| disappeared before ready | For example a temporary file. It is included in *files seen* |
| replaced after ready | A new file took the place of one that was already ready. openDMS would have read the old one, so look at the log |
| other items ignored | Subfolders and files of other types |
| problems | Errors. The log shows each with an error number |

**Log lines** contain time, file number, type, size in bytes, event and trigger. A
trigger of `timer` in a line other than `seen` also stands for Probe's own follow-up
checks. Besides `seen`, `placeholder`, `download requested`, `ready`, `rehash ok` and
`INCOMPLETE READ`, the log can contain `does not open yet`, `replaced`,
`disappeared`, `reappeared`, `read failed`, `download request failed` and lines about
the app, the folder and the Mac's sleep.

**Passed when** all of these hold:

- files seen 20, files ready 20
- **ready within 2 min including download 20**
- incomplete reads 0, rehash still due 0, rehash not possible 0
- arrived but not seen yet 0, replaced after ready 0, problems 0
- first seen by: launch and wake at least 1 each, better 3 each

**If something is off**, the saved log is needed:

- *Including download* below 20 but *without download* 20: only the downloads took
  too long. That is not a pass by itself. The owner and the developer look at the
  log and decide together. The log also shows whether Probe asked for the download
  at once (`placeholder` and `download requested` right after each other).
- Launch or wake is 0: that scan was not put to the test. A likely reason for wake is
  that iCloud delivered the files only after the Mac woke up, so an `event` found
  them. The log shows this as `Mac woke up` followed by `seen` with `event`. Without
  a line `Mac woke up` the Mac did not sleep, and step 11 has to be repeated.
- For the other numbers the log decides whether it is a failure.

**Limits.**

- Probe asks macOS not to slow it down in the background (App Nap). The real app
  must do the same, or this result does not apply to it.
- Probe notices a finished download with its look every second, not through a
  trigger. E1 therefore does not show whether macOS sends a file event when a
  placeholder gets its content. The real app must check waiting downloads itself.
- macOS opens half a JPEG, PNG or HEIC image without an error, so "opens" proves
  little for images. The repeated checksums are what finds an incomplete image.
