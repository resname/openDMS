# Experiment results

Counts and durations only. No file names, no document content and no personal data.
The experiments are described in section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md).

## Milestone 1

| # | Question | Guide | Status | Date | Result |
|---|---|---|---|---|---|
| E1 | Are all scans in iCloud Drive found in time and read completely? | [E1](E1-icloud-inbox.md) | simulated in the VM without iCloud, open with real iCloud | 2026-12-31 | see below |
| E4 | Does a crash ever lose or duplicate a file? | [command](../development.md#crash-test-e4) | passed in the VM | 2026-12-31 | 5,000 operations, 1,792 kills, 0 lost, 0 duplicated, 0 unresolved, see below |
| E5 | Does the app keep its folder access after an update? | [E5](E5-folder-access.md) | simulated in the VM, open on the owner's Mac | 2026-12-31 | see below |
| E7 | Does Qwen run reliably inside the app? | [E7](E7-qwen-in-app.md) | passed in the VM, open on the owner's Mac | 2026-12-31 | see below |

**E1 is passed** when 20 of 20 files are found and ready within 2 minutes of arriving
on the Mac, waking or launching, **including the iCloud download**, with 0 incomplete
reads. The count without the download is recorded as an explanation. If only the
downloads were too slow, the owner and the developer decide together.

### E4 in the development VM

`opendms-crashtest` files, corrects, undoes and renames at random with 200 invented files
in a temporary folder, while the process is killed with `SIGKILL`. Release build, one
seed after the other, on a virtual M1 Max with 8 cores that also did other work. Repeated
after the last changes to moves, folders and the check of finished moves.

| Seed | Operations | Kills | With an open entry | Lost | Duplicated | Unresolved | Checks | Seconds |
|---|---|---|---|---|---|---|---|---|
| 1 | 1000 | 341 | 281 | 0 | 0 | 0 | 644 | 104 |
| 2 | 1000 | 363 | 306 | 0 | 0 | 0 | 670 | 109 |
| 3 | 1000 | 391 | 308 | 0 | 0 | 0 | 739 | 115 |
| 4 | 1000 | 385 | 336 | 0 | 0 | 0 | 707 | 133 |
| 5 | 1000 | 312 | 253 | 0 | 0 | 0 | 588 | 97 |

The same seed does not kill at the same places twice, because that depends on the load of the
Mac as well. An earlier run of seed 4 had only 206 kills and never interrupted the undo of a
folder rename before `done`. The test reported that as not proven, and the run was repeated.

"With an open entry" counts the kills that left recovery something to do, 1,484 of 1,792.
The others came before the journal entry, after `done`, between two operations, or in
recovery after it had closed the entry in another way, for example as not moved.

Each check looks at every file, the index and the journal: after every kill, after every
recovery, and while every document is finally undone step by step back to the inbox. Every
result of an operation is compared with what was asked for, and everything that recovery
does and reports with the table in section 6.6 of the design.

**Where the process was killed**, all seeds together. 893 kills came exactly at a fault
point, 899 after a random time of 0 to 40 ms:

| Interrupted | Operations started | After the entry | After a new suffix | After the move | Before `done` | Timed |
|---|---|---|---|---|---|---|
| Filing | 1732 | 65 | 106 | 70 | 74 | 222 |
| Correction | 1355 | 51 | 79 | 55 | 68 | 149 |
| Undo of a move | 1077 | 43 | 27 | 45 | 44 | 161 |
| Folder rename | 654 | 25 | – | 13 | 17 | 73 |
| Undo of a folder rename | 182 | 8 | – | 7 | 12 | 20 |
| Recovery | – | 25 | – | 33 | 26 | 199 |
| Between two operations | – | – | – | – | – | 75 |

Every seed interrupted every fault point in every kind of operation at least once. Folders
never get a suffix. Recovery repeats a move only if its target is free, so it never needed
a new suffix either. Filings are fewer than half of the operations, because 200 files leave
the inbox faster than undos bring them back.

**The test can fail:** twenty deliberate mistakes in copies of the code, for example the
move before the journal entry, were each found with all three seeds that were tried, after
1 to 332 operations. Ten of them were tried only with an earlier, less strict version of the
checks.

**What E4 does not show:**

- `SIGKILL` is a crash of the process, not a power failure or a kernel panic. The system
  keeps what was written already, so nothing here proves that it reached the disk. **A real
  power cut was not tested.** The app puts every move on the disk with `fsync` and
  `F_FULLFSYNC`, but Apple makes no explicit promise for renames.
- The check of finished moves after a restart of the Mac never runs here, because the Mac is
  not restarted. Unit tests cover it: they put files back to their old places by hand.
- iCloud Drive, placeholders and other apps that change files are not part of it.
- The process is never killed while it opens the database.
- If a filing, a correction or a folder rename was killed, the target in its journal entry
  is not compared with what was asked for.

### E7 in the development VM

20 invented documents per run, macOS 27.3.1 on a virtual M1 Max with 23 GB. Each run
loads and unloads the model, in one process. Network access was blocked, and the tool
ran from the unpacked zip.

| Model | Run | Folder | Date | Sender | Invalid | Failed | Median s | MB before | MB loaded | MB after |
|---|---|---|---|---|---|---|---|---|---|---|
| Qwen3.5 4B | 1 | 20 | 20 | 20 | 0 | 0 | 2.6 | 4 | 2801 | 153 |
| Qwen3.5 4B | 2 | 20 | 20 | 20 | 0 | 0 | 2.7 | 153 | 2840 | 97 |
| Qwen3.5 4B | 3 | 20 | 20 | 20 | 0 | 0 | 2.7 | 97 | 2845 | 196 |
| Qwen3.5 2B | 1 | 17 | 18 | 19 | 0 | 0 | 1.7 | 4 | 1394 | 128 |

Planning measured folder 20, date 19 and sender 20 with 4B in Ollama.

**The first run with 4B failed:** folder 19, date 18, sender 19, 1 invalid answer. Two
settings of the MLX adapter were the cause, not the model or MLX. Both are now set in
`MLXClassifier`, and the prompt and the documents did not change:

- The adapter keeps back 200 of the 300 allowed tokens to close the answer. Answers need
  up to 132, so the last fields were filled with digits. The limit is now 600.
- The adapter left the model's thinking mode on. It is now off, as it was in planning.

**E7 is passed** when, on both machines, all 20 folders are right in all three runs with
4B, no answer is invalid, and memory after unloading is within 500 MB of the value
before loading.

### E1 and E5 simulated in the development VM

The signed probe watched an ordinary local folder. A script delivered 21 invented files.
Version 2 replaced version 1 before the last file.

| Delivery | Files | First seen by |
|---|---|---|
| One at a time | 5 | event |
| At once | 5 | event |
| While the probe was frozen for 40 seconds | 3 | event, after it continued |
| 60 MB, written in 24 parts over 25 seconds | 1 | event |
| While the probe was closed | 3 | launch |
| Three at once after the launch | 3 | event |
| After the update to version 2 | 1 | event |

- **Files:** 21 seen, 21 ready within 2 minutes, 0 incomplete reads, all 42 repeated
  checks after 1 and 10 minutes gave the same checksum, 0 problems.
- **Waiting times:** at most 41 seconds until a file was seen, because of the freeze, and
  1 second after the launch. The large file was not read before it was complete.
- **Folder access:** version 2 showed "Access restored" without choosing the folder again.

**This does not pass E1 or E5.** The simulation had no iCloud, no files without content,
no real sleep, no restart and no macOS check of a downloaded app. In an earlier try, the VM
also kept the access after a change of the signature, so it cannot show that the signature
matters. What is known about iCloud Drive from other sources is in
[How iCloud Drive behaves](icloud-drive.md).

## Limits to keep in mind

- **E5 proves read-only access only.** The probe has the entitlement
  `files.user-selected.read-only`, so that it cannot change the inbox. The real app
  needs read-write access, which has to be checked again with the real app.
- **E1 and E5 run without App Nap.** The probe asks macOS not to slow it down in the
  background. The real app has to do the same, or the measured times do not apply.
- **E1 does not show that a file event arrives when a download is finished.** The probe
  notices that with a look every second. The real app must check waiting downloads
  itself.
- **E1 does not measure iCloud's own delay** between the iPhone and the Mac. Times
  start when a file becomes visible on the Mac.
