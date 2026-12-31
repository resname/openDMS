# Experiment results

Counts and durations only. No file names, no document content and no personal data.
The experiments are described in section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md).

## Milestone 1

| # | Question | Guide | Status | Date | Result |
|---|---|---|---|---|---|
| E1 | Are all scans in iCloud Drive found in time and read completely? | [E1](E1-icloud-inbox.md) | open | – | – |
| E4 | Does a crash ever lose or duplicate a file? | – | open | – | – |
| E5 | Does the app keep its folder access after an update? | [E5](E5-folder-access.md) | open | – | – |
| E7 | Does Qwen run reliably inside the app? | [E7](E7-qwen-in-app.md) | passed in the VM, open on the owner's Mac | 2026-12-31 | see below |

**E1 is passed** when 20 of 20 files are found and ready within 2 minutes of arriving
on the Mac, waking or launching, **including the iCloud download**, with 0 incomplete
reads. The count without the download is recorded as an explanation. If only the
downloads were too slow, the owner and the developer decide together.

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
