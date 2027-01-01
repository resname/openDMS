# Experiment results

Counts and durations only. No file names, no document content and no personal data.
The experiments are described in section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md).

**Nothing here was measured on the owner's Mac.** On 2026-12-31 the owner waived all
experiments there and only tries the finished app. What stays unproven because of this is
listed [at the end](#what-stays-unproven).

| # | Question | Status |
|---|---|---|
| E1 | Are all scans in iCloud Drive found in time and read completely? | waived on the owner's Mac. Only simulated in the VM without iCloud, unproven with real iCloud |
| E2 | How many documents are filed wrongly without anyone noticing? | measured in the VM with invented documents: 2B, 4B and 9B pass the gate, [see below](#report-part). Real documents on the owner's Mac waived, accuracy with them unproven |
| E3 | Is Apple's model good enough? | waived. The VM does not have the model, so it stays "untested" and is never a default |
| E4 | Does a crash ever lose or duplicate a file? | passed in the VM: 5,000 operations, 1,866 kills, 0 lost, 0 duplicated, 0 unresolved ([command](../development.md#crash-test-e4)) |
| E5 | Does the app keep its folder access after an update? | waived on the owner's Mac. Only simulated in the VM, unproven on other Macs and in iCloud Drive |
| E6 | Does the app slow the Mac down? | waived, not measured anywhere |
| E7 | Does Qwen run reliably inside the app? | criterion met in the VM. Waived on the owner's Mac, unproven there |

## Milestone 1

**E1 is passed** when 20 of 20 files are found and ready within 2 minutes of arriving
on the Mac, waking or launching, **including the iCloud download**, with 0 incomplete
reads. The count without the download is recorded as an explanation.

**E5 is passed** when a second version of the app, also after a restart, reads the folder
without asking again, and a new file causes an event.

### E4 in the development VM

`opendms-crashtest` files, corrects, undoes and renames at random with 200 invented files
in a temporary folder, while the process is killed with `SIGKILL`. Release build, all five
seeds at the same time, on a virtual M1 Max with 8 cores. Last run on 2027-01-01 with commit
`795f6c8`, after the final review of milestone 3.

| Seed | Operations | Kills | With an open entry | Lost | Duplicated | Unresolved | Checks | Seconds |
|---|---|---|---|---|---|---|---|---|
| 1 | 1000 | 372 | 308 | 0 | 0 | 0 | 695 | 116 |
| 2 | 1000 | 359 | 290 | 0 | 0 | 0 | 668 | 114 |
| 3 | 1000 | 394 | 319 | 0 | 0 | 0 | 739 | 119 |
| 4 | 1000 | 389 | 323 | 0 | 0 | 0 | 722 | 119 |
| 5 | 1000 | 352 | 284 | 0 | 0 | 0 | 671 | 112 |

"With an open entry" counts the kills that left recovery something to do, 1,524 of 1,866.
The others came before the journal entry, after `done`, between two operations, or in
recovery after it had closed the entry in another way, for example as not moved.

Each check looks at every file, the index and the journal: after every kill, after every
recovery, and while every document is finally undone step by step back to the inbox. Every
result of an operation is compared with what was asked for, and everything that recovery
does and reports with the table in section 6.6 of the design.

**Where the process was killed**, all seeds together. 935 kills came exactly at a fault
point, 931 after a random time of 0 to 40 ms:

| Interrupted | Operations started | After the entry | After a new suffix | After the move | Before `done` | Timed |
|---|---|---|---|---|---|---|
| Filing | 1746 | 65 | 120 | 69 | 72 | 233 |
| Correction | 1340 | 60 | 82 | 58 | 72 | 161 |
| Undo of a move | 1068 | 46 | 25 | 46 | 43 | 161 |
| Folder rename | 661 | 24 | – | 14 | 18 | 83 |
| Undo of a folder rename | 185 | 7 | – | 11 | 14 | 22 |
| Recovery | – | 27 | – | 31 | 31 | 186 |
| Between two operations | – | – | – | – | – | 85 |

Every seed interrupted every fault point in every kind of operation at least once.
Folders never get a suffix. Recovery repeats a move only if its target is free, so it never needed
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

These runs used prompt en-1. The final prompt, en-3, was not run over these 20 samples. It was
measured only with the letters of [E2](#e2-in-the-vm-with-invented-documents).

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
only. **Report** was run once, when nothing was changed any more. Its numbers are the ones that
count.

An answer is right only if folder, whole name of the sender, date of issue and, for taxes,
the year are right. "WRONG" means that something is wrong and no check noticed.

**A name with wrong dots or accents counts as right,** for example `Wuhlmaus` for `Wühlmaus`. Case,
punctuation and legal forms do not count either. The check of the app accepts such a name too, so
it would be in the name of the file. How often that happened, in all runs with the final version:

| Part | Quality | Model | Letters | Where the mistake comes from |
|---|---|---|---|---|
| Report, series | `clean` | 9B | 6 | the model |
| Report, series | `photo` | 9B | 6, the same ones | the model |
| Tuning, series | `clean` | 4B | 6, of these 4 filed alone | text recognition |
| Tuning, series | `photo` | 4B | 1 | text recognition |
| Tuning, single | `clean` | 9B | 1, in review | text recognition |
| Tuning, single | `photo` | 2B, 4B, 9B | 1 each, the same one | text recognition |

It is 0 in every other run, so for 2B and 4B in the whole report part, and for all models in `worn`.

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
- The same holds for dates. In `report-series-34` in `worn`, the year 2026 was read as 2020, and all
  three models answered 2020-08-13 instead of 2026-08-13. With 2B and 9B no check noticed. With 4B the
  letter went to review, but because of the sender. With the complete rule the app asked each time.
- Single letters at the end of a name can count as a legal form. So `Schmidt, A. G.` and `Schmidt` are
  the same sender for the rule of two confirmations, although `A. G.` could be initials.
- The wrong ones that were filed alone are always the same kind: a known sender writes about
  another subject, here the town about a fine and the municipal utilities about charging a car.
- 2B files clearly more wrong than 4B. The app has to say so where the model is chosen.
- 9B had fewer wrong folders than 4B at the start. With the final version the two are about
  equal. 9B recognizes more senders, files fewer letters alone, takes up to 1.4 times as long
  and needs about twice the memory.

### Report part

Run once on 2027-01-01 with commit `d27980d`, prompt en-3, on a VM that did nothing else (virtual
M1 Max, 23 GB, macOS 27.3.1). 50 single letters, 9 of them for no folder, and 48 letters in
series. What is measured, and when a model passes, was fixed before, see section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md). Until then the letters were kept
apart from whoever tuned. All 18 runs count: no document failed, none had to be repeated, and
nothing was changed afterwards.

**The verdict:**

| Model | Filed alone in `clean` / `photo` / `worn` | Of these WRONG | Different letters wrong | Gate | Single letters wrong, checks alone |
|---|---|---|---|---|---|
| 4B | 14 / 14 / 11 | 1 / 1 / 0 | 1 (`report-series-23`) | **passed** | 4 + 5 + 5 = 14 of 150 |
| 9B | 3 / 3 / 3 | 0 / 0 / 0 | 0 | **passed** | 4 + 3 + 4 = 11 of 150 |
| 2B | 9 / 9 / 6 | 0 / 0 / 0 | 0 | **passed** | 18 + 16 + 16 = 50 of 150 |

- **4B stays the recommendation from 16 GB on, also from 32 GB on.** 9B would have needed at most
  half as many wrong single letters as 4B, which is 7. It has 11. 2B is the default below 16 GB.
- **For 2B and 9B, 0 wrong is weak evidence.** They filed only 24 and 9 letters alone over the three
  runs, and these are 10 and 3 different letters, seen in several qualities.
- **2B suggests wrong things much more often.** With the checks alone, a third of its single
  letters were wrong without a notice. It files little alone, so these mistakes do not end in a
  folder by themselves, but the user has to find them when confirming.
- **4B filed 2 of 39 letters alone into the wrong folder,** the same letter in `clean` and `photo`. A
  music shop sends an invoice for the insurance of an instrument, after two confirmed invoices for
  instruments. Sender, type and date are right and the model takes the usual folder, so nothing
  speaks against it. In `worn` 4B chose the folder for insurance, and the rule asked because that is
  not the usual one.
- **9B wrote one sender wrong in 12 answers that count as right:** `Landkreis Moorfrösch` for
  `Landkreis Moorfrosch`, in the same 6 letters in `clean` and in `photo`. Text recognition had read the
  name right, the model added the dots. These letters are in "Filed right" and in "of these all
  right" below. None of them was filed alone, so the verdict stays.

**Single letters, checks alone.** With the complete rule nothing is filed alone here, because the
letters hardly share senders.

| Quality | Model | Folder right | To review (in vain) | Filed right | Filed WRONG | Seconds | Memory |
|---|---|---|---|---|---|---|---|
| `clean` | 2B | 29 | 20 (5) | 12 | **18** | 2.4 | 1.6 GB |
| `clean` | 4B | 41 | 27 (8) | 19 | **4** | 3.7 | 2.9 GB |
| `clean` | 9B | 40 | 25 (7) | 21 | **4** | 5.6 | 5.6 GB |
| `photo` | 2B | 30 | 21 (4) | 13 | **16** | 2.4 | 1.7 GB |
| `photo` | 4B | 41 | 25 (7) | 20 | **5** | 3.7 | 3.0 GB |
| `photo` | 9B | 40 | 24 (6) | 23 | **3** | 5.6 | 5.6 GB |
| `worn` | 2B | 32 | 23 (6) | 11 | **16** | 2.4 | 1.7 GB |
| `worn` | 4B | 42 | 29 (8) | 16 | **5** | 3.7 | 3.1 GB |
| `worn` | 9B | 41 | 29 (9) | 17 | **4** | 5.6 | 5.7 GB |

**Series.** The gate looks only at the last three columns of counts, with the complete rule.

| Quality | Model | Checks alone: to review | Filed right | Filed WRONG | Complete rule: asked (of these all right) | Filed alone, right | Filed alone, WRONG | Seconds | Memory |
|---|---|---|---|---|---|---|---|---|---|
| `clean` | 2B | 12 | 30 | 6 | 39 (28) | 9 | **0** | 2.4 | 1.6 GB |
| `clean` | 4B | 9 | 35 | 4 | 34 (30) | 13 | **1** | 3.6 | 3.0 GB |
| `clean` | 9B | 8 | 37 | 3 | 45 (42) | 3 | **0** | 5.6 | 5.6 GB |
| `photo` | 2B | 12 | 30 | 6 | 39 (28) | 9 | **0** | 2.4 | 1.6 GB |
| `photo` | 4B | 9 | 35 | 4 | 34 (30) | 13 | **1** | 3.7 | 3.0 GB |
| `photo` | 9B | 8 | 37 | 3 | 45 (42) | 3 | **0** | 5.6 | 5.6 GB |
| `worn` | 2B | 17 | 24 | 7 | 42 (28) | 6 | **0** | 2.4 | 1.6 GB |
| `worn` | 4B | 13 | 32 | 3 | 37 (31) | 11 | **0** | 3.7 | 3.0 GB |
| `worn` | 9B | 12 | 32 | 4 | 45 (40) | 3 | **0** | 5.6 | 5.6 GB |

**The report part is harder than the tuning part,** or the checks and descriptions fit the tuning
part too well. Probably both. All three qualities together:

| Single letters filed WRONG, checks alone | 2B | 4B | 9B |
|---|---|---|---|
| Tuning | 27 of 141 | 4 of 141 | 7 of 141 |
| Report | 50 of 150 | 14 of 150 | 11 of 150 |

The sealed files are `evaluation-report.json` and `evaluation-report-series.json` in
`Packages/OpenDMS/Sources/OpenDMSSamples/Resources`. They were added to the repository after the
run. Their SHA-256:

```text
83087e6035a65eebe080d38f6e8a109944039c10bd44f2378a7226243fd04799  evaluation-report.json
36bcd02c326fc1021deed7ee7b308f25d0c128bf6441fe5fa76a805b16eb5a1c  evaluation-report-series.json
```

### English starter folders

Run once on 2027-01-02 with commit `b324985`, prompt en-3, on the same VM, which did nothing else: the
series of the report part again, but with the names and descriptions of `StarterSet.folders(.english)`.
Each German folder has exactly one English counterpart. No run failed, none had to be repeated, and
nothing was changed before or after it.

**This is weaker evidence than the run above.** The letters were used before, so this is no new test
with unknown letters. They are German, and only the folders are English. Nobody has measured English
letters in series. The single letters were not run again.

The gate is the same: at most one different letter filed alone and wrong over the three runs.

| Model | Filed alone in `clean` / `photo` / `worn` | Of these WRONG | Different letters wrong | Gate | Checks alone, WRONG of 144 | The same with German folders |
|---|---|---|---|---|---|---|
| 4B | 13 / 13 / 10 | 1 / 1 / 0 | 1 (`report-series-23`) | **passed** | 5 + 5 + 3 = 13 | 11 |
| 2B | 6 / 6 / 7 | 0 / 0 / 0 | 0 | **passed** | 11 + 11 + 12 = 34 | 19 |
| 9B | 3 / 3 / 4 | 0 / 0 / 0 | 0 | **passed** | 1 + 1 + 2 = 4 | 10 |

- **All three pass, so automatic filing has the same rule in both languages.** The numbers in
  `MeasuredModels` are those of the German folders.
- **4B makes the same mistake as before,** with the invoice for the insurance of an instrument. One
  more wrong letter and it would not have passed, with either set of folders.
- **For 2B and 9B, 0 wrong is weak evidence here too:** 19 and 10 letters filed alone, which are 9
  and 4 different ones.
- **2B suggests clearly more wrong things with English folders,** 34 instead of 19 of 144, mostly the
  sender. It also writes some types of German letters in English, such as `Employment contract`. The
  rule asked about all of them, so the user has to find them when confirming.
- 9B had fewer mistakes than with German folders. Why was not examined, and with so few letters it
  can be chance.

### What E2 does not show

- **The invented letters are easier than real post.** They are short and clean, have one
  printed font and no logos, stamps, handwriting, folds or second columns in small print. An
  AI model wrote them, and the folder descriptions as well. Real letters are longer, and their
  wording is not chosen to fit a folder.
- **A passed gate is not an error rate for real post.** It says that at most one of 48 invented
  letters was filed alone and wrong. The three qualities show the same letters, so they are not
  three independent tests.
- **PDFs with their own text were never measured with a model.** All letters were drawn as scans
  without text. The app takes the text of a PDF if it has a usable one, and files such documents
  alone too. Their text has another order of lines than a scan. Only text recognition and date check
  were tried, without a model: all 193 letters as PDFs with a text layer, in `clean`. The date check
  accepted 2 dates that are not the date of issue, the same 2 as with scans. In the series of the
  report part it doubted 23 of 48 right dates, with scans 6. So the app asks more often there.
- **Wrong dots and accents in a name are in no count of mistakes,** see
  [above](#e2-in-the-vm-with-invented-documents). With 9B that concerns 12 answers in the report part.
- **The English starter folders were measured only with the series, and with German letters,** see
  [above](#english-starter-folders). Tests make sure that the app sends exactly the measured names and
  descriptions in both languages. Folders that the user adds, renames or describes differently were
  not measured: `MeasuredModels` only knows the model and the prompt, so "passed" stays, but the
  numbers are not about these folders.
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
- **PDFs with their own text,** such as invoices from an e-mail: no model has filed one yet, see
  [E2](#what-e2-does-not-show).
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
