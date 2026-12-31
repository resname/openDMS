# E5: Does the app keep its folder access after an update?

## What it is for

You allowed Probe once to read your test folder. macOS should remember this when a
newer version replaces the app, and after a restart. Otherwise openDMS would ask
again after every update. Do [E1](E1-icloud-inbox.md) first.

**Time:** about 10 minutes.

## What you need

- Probe version 1 in the Applications folder and the folder `Probe Test` from E1
- `Probe-2.zip`
- The iPhone and one more harmless scan or photo

## Steps

1. Open Probe version 1. It shows **Probe version 1** on blue and **Access
   restored**. Choose Probe → **Quit Probe**.
2. Double-click `Probe-2.zip`. A folder `Probe-2` appears.
3. Drag `Probe.app` from `Probe-2` into the Applications folder and click
   **Replace**.
4. Open Probe. If macOS says that it cannot check the app, click **Done** (not
   **Move to Trash**) and use System Settings → **Privacy & Security** → **Open
   Anyway**, as in E1. This is expected and does not count as a question about the
   folder.
5. The window now shows **Probe version 2** on green. Write down:
   - Does it say **Access restored** or **Access lost**? If it says **The saved
     permission works, but the folder cannot be read yet**, wait 2 minutes. Probe
     keeps trying. Write down whether it changes.
   - Did macOS ask anything else, for example about access to files or to data of
     other apps? If so, take a screenshot before you answer.
6. If it says anything other than **Access restored**, do not choose the folder
   again. Click **Save Log** and stop here.
7. Save one more scan from the iPhone into `Probe Test`. Write down whether a line
   with `seen` and the trigger `event` appears within 2 minutes after the file is
   visible in Finder on the Mac.
8. Restart the Mac. Open Probe if it does not open by itself. Write down again
   what it says and whether macOS asked anything. As in step 5, give it 2 minutes if
   the folder cannot be read yet.
9. Click **Save Log**, then **Copy Summary**.

Do not click **Start New Run…**.

## What to send back

- Your notes from steps 5, 7 and 8, and any screenshot
- The summary line
- If access was lost or no `event` line appeared: the saved log. It contains no
  file names and no content.

## Clean up

When we have confirmed that the results are complete:

1. Quit Probe and move it from the Applications folder to the Trash.
2. Move `Probe-1.zip`, `Probe-2.zip` and the folders `Probe-1` and `Probe-2` to the
   Trash.
3. Move the folder `Probe Test` in iCloud Drive to the Trash, and delete
   `large-sample.pdf` on the iPhone.
4. Probe's own data is in your Library: in Finder, choose Go → **Go to Folder…**,
   enter `~/Library/Containers`, and move the folder of Probe to the Trash. Finder
   may show it as `Probe` or as `io.github.resname.opendms.probe`.

## How to read the result

This part is for whoever evaluates the result.

**Passed when** version 2 shows **Access restored** without a question about the
folder, also after the restart, and the new scan is `seen` with trigger `event`.
**Access restored** appears only after Probe has really listed the folder. A short
delay after the restart is not a failure, but the log then shows `folder cannot be
read` with an error number. If this never changes, access was not restored in
practice.

The log can also say `saved permission was outdated, renewed`. That is not a failure.
`renewal failed` is a finding, because access could be lost at a later launch.
`no file events from macOS` means that E5 has failed.

**What this does not prove.** Probe has read-only access to the folder. The real
app also moves files, so it needs read-write access. That is a different
permission and has to be checked with the first version of the real app.
