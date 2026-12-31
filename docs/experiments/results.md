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
| E7 | Does Qwen run reliably inside the app? | – | open | – | – |

## Limits to keep in mind

- **E5 proves read-only access only.** The probe has the entitlement
  `files.user-selected.read-only`, so that it cannot change the inbox. The real app
  needs read-write access, which has to be checked again with the real app.
- **E1 and E5 run without App Nap.** The probe asks macOS not to slow it down in the
  background. The real app has to do the same, or the measured times do not apply.
- **E1 does not measure iCloud's own delay** between the iPhone and the Mac. Times
  start when a file becomes visible on the Mac.
