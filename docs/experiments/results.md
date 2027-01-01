# Experiment results

Counts and durations only. No file names, no document content and no personal data.
The experiments are described in section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md).

**Nothing here was measured on the owner's Mac.** On 2026-12-31 the owner waived all
experiments there and only tries the finished app. What stays unproven because of this is
listed [at the end](#what-stays-unproven).

| # | Question | Status |
|---|---|---|
| E1 | Are all scans in iCloud Drive found in time and read completely? | simulated in the VM without iCloud, open with real iCloud |
| E2 | How many documents are filed wrongly without anyone noticing? | measured in the VM with invented documents, [see below](#e2-in-the-vm-with-invented-documents); real documents waived |
| E3 | Is Apple's model good enough? | waived. The VM does not have the model, so it stays "untested" |
| E4 | Does a crash ever lose or duplicate a file? | passed in the VM: 5,000 operations, 1,769 kills, 0 lost, 0 duplicated, 0 unresolved ([command](../development.md#crash-test-e4)) |
| E5 | Does the app keep its folder access after an update? | simulated in the VM, open on other Macs |
| E6 | Does the app slow the Mac down? | waived |
| E7 | Does Qwen run reliably inside the app? | met in the VM, not run on the owner's Mac |

## Milestone 1

**E1 is passed** when 20 of 20 files are found and ready within 2 minutes of arriving
on the Mac, waking or launching, **including the iCloud download**, with 0 incomplete
reads. The count without the download is recorded as an explanation.

**E5 is passed** when a second version of the app, also after a restart, reads the folder
without asking again, and a new file causes an event.

### E4 in the development VM

`opendms-crashtest` files, corrects, undoes and renames at random with 200 invented files
in a temporary folder, while the process is killed with `SIGKILL`. Release build, all five
seeds at the same time, on a virtual M1 Max with 8 cores that also did other work. Repeated
after the last changes to recovery, undo and the check of finished moves.

| Seed | Operations | Kills | With an open entry | Lost | Duplicated | Unresolved | Checks | Seconds |
|---|---|---|---|---|---|---|---|---|
| 1 | 1000 | 342 | 279 | 0 | 0 | 0 | 638 | 123 |
| 2 | 1000 | 357 | 296 | 0 | 0 | 0 | 666 | 126 |
| 3 | 1000 | 402 | 326 | 0 | 0 | 0 | 756 | 132 |
| 4 | 1000 | 349 | 290 | 0 | 0 | 0 | 647 | 125 |
| 5 | 1000 | 319 | 260 | 0 | 0 | 0 | 604 | 118 |

"With an open entry" counts the kills that left recovery something to do, 1,451 of 1,769.
The others came before the journal entry, after `done`, between two operations, or in
recovery after it had closed the entry in another way, for example as not moved.

Each check looks at every file, the index and the journal: after every kill, after every
recovery, and while every document is finally undone step by step back to the inbox. Every
result of an operation is compared with what was asked for, and everything that recovery
does and reports with the table in section 6.6 of the design.

**Where the process was killed**, all seeds together. 884 kills came exactly at a fault
point, 885 after a random time of 0 to 40 ms:

| Interrupted | Operations started | After the entry | After a new suffix | After the move | Before `done` | Timed |
|---|---|---|---|---|---|---|
| Filing | 1752 | 69 | 115 | 72 | 74 | 225 |
| Correction | 1332 | 49 | 77 | 58 | 63 | 151 |
| Undo of a move | 1071 | 39 | 22 | 44 | 43 | 155 |
| Folder rename | 657 | 23 | – | 11 | 16 | 73 |
| Undo of a folder rename | 188 | 8 | – | 9 | 14 | 22 |
| Recovery | – | 25 | – | 27 | 26 | 196 |
| Between two operations | – | – | – | – | – | 63 |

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
before loading. Met in the VM, not run on the owner's Mac.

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

## E2 in the VM with invented documents

`opendms-eval invented` draws invented letters as scans and runs the code of the app over
them: text recognition, model, checks. Models are Qwen3.5 with 4 bits, in the quality
`photo` (a photographed page) unless another one is named. The time is the median per
document with text recognition; the VM often did other work at the same time.

There are two parts, written by two authors. **Tuning** has 47 single letters, 8 of them for
no folder, and 48 letters in 8 series of the same senders, 6 of them for another folder than
the rest of the series. Prompt, folder descriptions and checks were changed with this part
only. **Report** is run once, when nothing is changed any more. Its numbers are the ones that
count.

An answer is right only if folder, whole name of the sender, date of issue and, for taxes,
the year are right. "WRONG" means that something is wrong and no check noticed.

### Tuning

First the checks alone, over the single letters. "In vain" counts letters in review although
every answer was right.

| Step | Model | Folder right | To review | In vain | Filed right | Filed WRONG |
|---|---|---|---|---|---|---|
| Start: prompt en-1 | 2B | 33 | 16 | 0 | 16 | **15** |
| | 4B | 42 | 13 | 0 | 26 | **8** |
| | 9B | 44 | 13 | 0 | 31 | **3** |
| Doubt about date of issue and tax year | 2B | 33 | 19 | 2 | 15 | **13** |
| | 4B | 42 | 19 | 2 | 24 | **4** |
| Longer folder descriptions, address removed from the sender | 4B | 46 | 18 | 3 | 27 | **2** |
| Prompt en-2: which date, year and sender are meant | 2B | 39 | 17 | 2 | 19 | **11** |
| | 4B | 46 | 18 | 2 | 26 | **3** |
| Prompt en-3: sender again "exactly as written" | 2B | 40 | 16 | 2 | 22 | **9** |
| | 4B | 44 | 21 | 3 | 26 | **0** |
| Doubt about a sender without a name | 9B | 45 | 17 | 3 | 29 | **1** |
| Taxes described more clearly (**final**) | 2B | 40 | 17 | 2 | 22 | **8** |
| | 4B | 45 | 20 | 3 | 27 | **0** |
| | 9B | 45 | 17 | 3 | 29 | **1** |

- The date and year checks halved the wrong ones with 4B, from 8 to 4. In the
  text that Vision reads from the single letters and the 20 samples in the quality `photo`,
  they accept 57 of 60 right dates of issue and refuse all 121 other dates (`clean`: 56 of 59
  and 121). `worn` and the series are not in these numbers. The checks were written while looking at these letters, so
  they will do worse elsewhere.
- Known weak points of the wording, left as they are because it is frozen:
  - The longer description of "Steuern" was written because of one letter of the tuning part,
    and 9B still files that letter wrong.
  - The description of "Rechnungen & Garantien" is close to two letters of the tuning part. The
    counts here flatter it. The report part measures it independently.
  - The prompt says that the date of issue is not the date of a purchase. On a till receipt it is.
- en-2 made the models leave out the sender or shorten it. en-3 took that back.
- With the quality `clean`, the start was the same: 15, 8 and 3 filed wrong. `worn` was not
  measured at the start.
- The quality `poor` cannot be read. With 2B all 47 letters went to review. It was not run
  again with the later steps.
- The same letters were used to change and to measure. These counts are therefore too good.

**Automatic filing.** The app files alone only what passes the checks and what the user has
put into the same folder twice before, with the same sender and type. To measure this, a
simulated user decides rightly about every letter that the app asks about, one after the
other. The single letters hardly share senders, so nothing at all was filed alone there, with
any model. Only the series say something:

| Step | Model | Asked | Of these all right | Filed alone, right | Filed alone, WRONG |
|---|---|---|---|---|---|
| Prompt en-1 with the new checks | 2B | 35 | 23 | 12 | **1** |
| | 4B | 30 | 30 | 18 | **0** |
| Longer folder descriptions | 4B | 32 | 32 | 16 | **0** |
| Prompt en-2 | 2B | 32 | 22 | 14 | **2** |
| | 4B | 28 | 28 | 19 | **1** |
| Prompt en-3 | 2B | 34 | 24 | 13 | **1** |
| | 4B | 32 | 32 | 16 | **0** |
| Doubt about a sender without a name | 9B | 35 | 34 | 13 | **0** |
| Taxes described more clearly (**final**) | 2B | 37 | 29 | 11 | **0** |
| | 4B | 30 | 29 | 17 | **1** |
| | 9B | 35 | 34 | 13 | **0** |
| Final, but earlier decisions not shown to the model | 2B | 33 | 24 | 14 | **1** |
| | 4B | 32 | 28 | 16 | **0** |

0 or 1 wrong is the same result here. A single letter, a fine for speeding that 4B puts under
the town's other letters, decides it, and it changed sides with small changes of the
descriptions. The final version was not chosen for its count in the series: with 4B the version
before had 0. Showing earlier decisions to the model gave 3 (4B) and 2 (2B) more right folders.

"Of these all right" needs one click. A letter of a known sender about another subject is the
dangerous case: the model then tends to the usual folder, and no check can see that.

**The final version in all qualities.** 47 single letters with the checks alone, 48 letters in
series with the complete rule. In `worn` the text recognition reads about 92 percent of the
words, which is closest to a bad scan. Seconds and memory are from an earlier run, because other
work ran in the VM during this one. No document failed or had to be repeated.

| Quality | Model | Single letters: to review (in vain) | Filed right | Filed WRONG | Series: asked | Filed alone | Of these WRONG | Seconds | Memory |
|---|---|---|---|---|---|---|---|---|---|
| `clean` | 2B | 15 (1) | 21 | **11** | 33 | 15 | **1** | 2.3 | 1.6 GB |
| `clean` | 4B | 21 (1) | 25 | **1** | 29 | 19 | **1** | 3.8 | 3.0 GB |
| `clean` | 9B | 15 (1) | 30 | **2** | 35 | 13 | **0** | 5.2 | 5.6 GB |
| `photo` | 2B | 15 (1) | 24 | **8** | 37 | 11 | **0** | 2.8 | 1.9 GB |
| `photo` | 4B | 19 (1) | 28 | **0** | 30 | 18 | **1** | 4.5 | 3.0 GB |
| `photo` | 9B | 15 (1) | 31 | **1** | 35 | 13 | **0** | 5.8 | 5.7 GB |
| `worn` | 2B | 16 (0) | 23 | **8** | 40 | 8 | **0** | 2.7 | 1.8 GB |
| `worn` | 4B | 19 (1) | 25 | **3** | 32 | 16 | **0** | 5.5 | 3.2 GB |
| `worn` | 9B | 17 (1) | 26 | **4** | 35 | 13 | **0** | 6.0 | 5.7 GB |

- Before the text recognition was improved and the date check was opened again after reviews, the
  checks sent 17 to 22 single letters to review, filed 19 to 29 right and the same numbers wrong.
  Two invoices explain most of the difference: their labels and dates now stand on one line, so
  the date of issue is no longer doubtful. The changes of the date check alone changed no letter
  here, so only unit tests show what they are worth.
- In the series, two models no longer file the lawn mower of the car dealer alone in `worn`. In
  `clean`, 2B now files an invoice for charging an electric car alone into the wrong folder. Before,
  it had also taken a wrong date, and only the doubt about that had stopped it.
- A document also goes to review if a part of a page could not be read. That happened to none of
  the 95 letters in any quality.
- Known limits of the date check: it accepts `Elternabend, Dienstag, 14.04.2026` or a date after
  `Angebotsdatum` if the letter's own date is missing, only after a weekday, or older and only in a
  sentence, and the date of a table at the top if no other date is clearly marked. An invitation
  with town and date goes to review if it is scanned after the event. A reminder with
  `Rechnungsdatum` whose own date stands only in a sentence gets the date of the invoice.
- Known limits of joining labels and values: it also joins the rows of a payment table without
  amounts. Of a label that is broken over two lines, it joins the second half, as in `datum
  28.01.2026`, which can make the right date doubtful. On tilted pages a value can be joined
  with the label of the next row: 3 of 52 joined lines in `worn`, all amounts or numbers, none in
  `clean` and `photo`. With dates it did not happen on 224 more pages in `worn`, but it could mark a
  wrong date. `Datum` with an empty value can get a date from a column beside it. Two
  narrow columns whose lines begin with dates can be joined too, which only leads to doubt.
- On worn pages a misread name of the sender stays unnoticed, because the checks compare the
  answer with the same misread text. It ends up in the file name. It does not lead to automatic
  filing as long as the user has not confirmed the same misspelled name twice.
- The wrong ones that were filed alone are always the same kind: a known sender writes about
  another subject, here the town about a fine and the municipal utilities about charging a car.
- 2B files clearly more wrong than 4B. The app has to say so where the model is chosen.
- 9B had fewer wrong folders than 4B at the start. With the final version the two are about
  equal. 9B recognizes more senders, files fewer letters alone, takes up to 1.4 times as long
  and needs about twice the memory.

### Report part

What is measured, and when a model passes, was fixed before the run, see section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md).


Not run yet. It follows when prompt, descriptions and checks are frozen.

### What E2 does not show

- **The invented letters are easier than real post.** They are short and clean, have one
  printed font and no logos, stamps, handwriting, folds or second columns in small print. An
  AI model wrote them, and the folder descriptions as well. Real letters are longer, and their
  wording is not chosen to fit a folder.
- Titles are part of the file name, but nobody noted the right ones. Wrong titles are not in
  any number.
- The simulated user never makes a mistake, and always uses the same words as the model for
  the type of a document.
- The model sees other examples than in the app. Here they are the last three decisions about any
  sender that the text names, the oldest first and also if they are the same. The app takes the
  newest of one sender first, leaves out equal ones, and fills up with similar letters of other
  senders.
- A document that could not be read or asked about because of an error, for example because Vision
  failed while the GPU was busy, is tried again up to twice for each step. That never happens
  because of an answer. The reports count these repeats.
- Apple's model was not measured.

## What stays unproven

- **Real documents.** All of them here are invented, see [E2](#what-e2-does-not-show).
- **Real iCloud Drive:** whether every scan arrives in time, and whether folder access there
  survives an update.
- **Apple's model:** nobody has seen it file a document.
- **Other Macs:** speed, memory and stutter while somebody works with the Mac.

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
