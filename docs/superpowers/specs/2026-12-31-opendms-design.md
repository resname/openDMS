# openDMS design

Status: approved on 2026-12-31
Date: 2026-12-31

Markers used in this document:

- **[Decided]**: the project owner decided this.
- **[Call]**: a design choice made while writing. It stands unless the owner objects.
- **[Verified]**: checked in official documentation, in the macOS 27.3 SDK, or by an experiment in the development VM.
- **[Unverified]**: an assumption that an experiment in this document must confirm.

## 1. Intent

The owner scans paper documents with an iPhone and wants them filed without manual work. Today that takes a cloud AI service, a commercial app or a server. openDMS does it on the Mac: it reads each new document, works out what it is with a local AI model, gives it a sensible name and moves it into the right folder.

The filing system is made of ordinary folders and files in iCloud Drive. It stays usable on the iPhone, and it stays usable if openDMS disappears.

### Goals

1. A document saved to the inbox folder on the iPhone ends up correctly named in the right folder, or in a review list.
2. No document is ever lost, overwritten or altered. Every move and rename can be undone.
3. OCR and AI run locally. Document content never goes to a cloud AI service.
4. Documents can be searched and corrected on the Mac.
5. The app runs smoothly next to other work and picks a model that suits the Mac.

### Anti-goals

The project has failed, even if it technically works, if:

- the owner cannot trust it and checks every folder by hand;
- a wrong guess is filed silently instead of being shown for review;
- the files only make sense inside the app.

## 2. Decisions and constraints

| Topic | Decision |
|---|---|
| Platform | macOS only. Other platforms influence architecture, but get no features and no work packages. **[Decided]** |
| Technology | Swift throughout, with a separate core. **[Decided]** |
| Audience of version 1 | The owner only. The source is public; there is no notarized build. **[Decided]** |
| Folders | Fresh start with a small starter set that the user edits. **[Decided]** The set itself is in section 5. |
| File content | Never changed. The app only renames and moves. No PDF conversion, no added text layer. **[Decided]** |
| Uncertain cases | Go to review, never filed on a guess. **[Decided]** |
| Autonomy | Every document needs confirmation at first. After 30 decisions the app begins to file alone, if the chosen model has passed E2 (section 13). **[Decided]** Qwen3.5 2B, 4B and 9B have passed. With any other model every document needs confirmation for good, unless the user switches automatic filing on. In both cases the app files alone only what the user has confirmed twice before, see 6.4. **[Call]** |
| Model choice | Picked automatically from the Mac's hardware, can be overridden in settings. **[Decided]** |
| Background | A setting decides whether the app keeps running in the background or only works while open. **[Decided]** |
| Interface languages | English and German. **[Decided]** |
| Documents | Mostly German, private use. **[Decided]** |
| License | GPLv3, already in the repository. |
| Minimum system | macOS 27. **[Call]** |

**Why macOS 27.** Its Foundation Models framework has a `LanguageModel` protocol that covers Apple's own model and other local models **[Verified]**. It runs only on Apple silicon, so there is one hardware family to support. The owner's Mac and the VM can both run it.

**Why no App Store.** The Free Software Foundation holds that Apple's store terms conflict with the GPL. Direct download avoids the question.

### Environments

| | Development VM | Owner's Mac |
|---|---|---|
| Hardware | Virtual M1 Max, 24 GB RAM | M1 Max (sold with 32 or 64 GB) |
| System | macOS 27.3.1, Xcode 27.3 | macOS 27 needed **[Unverified]**. Xcode not needed |
| iCloud | Not assumed | Yes |
| Apple's on-device model | Not available (`deviceNotEligible`) **[Verified]** | Expected **[Unverified]** |
| Apple Vision OCR in German | Works **[Verified]** | Expected |
| Qwen3.5 through MLX (run by Ollama) | Works **[Verified]** | Expected |

Apps and test tools for the owner's Mac are built in the VM and copied over. The owner allows them once in System Settings.

No sensitive documents and no credentials belong in the VM's repository checkout.

## 3. Approaches considered

### Technology

| | (a) All Swift, separate core | (b) SwiftUI and Rust core | (c) Tauri |
|---|---|---|---|
| Quality on macOS | Very good | Very good | Web interface, less native |
| Vision, Foundation Models, MLX | Direct | Direct, but only on the Swift side | Only through extra Swift code |
| Other platforms later | Core partly reusable, new interface | Core reusable, new interface | Interface and core largely reusable |
| Complexity | One language, one build | Two languages and a bridge | Up to three languages |

**Chosen: (a). [Decided]** The hard parts (iCloud, OCR, models, menu bar) are Mac-specific in every variant. The portable part is small: rules, file names, checks and prompts. The Rust to Swift bridge UniFFI documents only partial Swift 6 support.

**The price:** a Windows or Linux version would need a new interface and possibly a new core. If such a version were certain within about a year, (c) would be the better choice.

### Background operation

- **Menu bar app that can start at login. Chosen. [Call]** One process and one place for permissions.
- Separate background service: survives quitting the app, but needs a second program, communication between the two and separate permissions. Not worth it here.

### Text recognition

- **Apple Vision only. Chosen for version 1. [Call]** Built in, about one second per page in the VM.
- Vision model for everything: slower, and can invent text.
- Vision model for hard scans only: sensible later. Version 1 sends hard scans to review.

## 4. Architecture

```text
┌───────────────────────────── App (SwiftUI) ─────────────────────────────┐
│ Menu bar item │ Review │ Library and search │ History │ Settings         │
└────────────────────────────────────┬────────────────────────────────────┘
┌────────────────────────────────────▼────────────────────────────────────┐
│ OpenDMSCore (Swift, Foundation only)                                    │
│ Pipeline │ Checks │ File names │ Folder rules │ Prompt │ Journal logic  │
└──┬───────────────┬────────────────┬────────────────┬────────────────┬───┘
 TextRecognizer  DocumentClassifier  FileStore      InboxWatcher     Store
   │               │                │                │                │
 Vision, PDFKit  Apple / MLX /     coordinated     file events      SQLite
                 HTTP / Scripted   moves           and rescans
```

| Unit | Purpose | Depends on |
|---|---|---|
| `OpenDMSCore` | All decisions. Defines the five protocols above. No Apple interface, OCR, AI or database framework. | Foundation |
| `OpenDMSPlatform` | Implements the protocols with Apple frameworks and libraries. | Core, Vision, PDFKit, Foundation Models, MLX, GRDB |
| `openDMS` app | Windows, menu bar, settings. No filing logic. | Core, Platform |
| `opendms-eval` | Command-line tool for the accuracy experiments. Reads files, never moves them. | Core, Platform |

Core and Platform are Swift packages, so most tests run with `swift test` and need no signing. The Xcode project holds only the app.

### Classifier backends

All four implement `DocumentClassifier`: text and folder list in, structured result out.

| Backend | Use |
|---|---|
| `ScriptedClassifier` | Fixed answers for automated tests |
| `HTTPClassifier` | Ollama over its own interface (`/api/chat`, which can refuse to cut a prompt), for development or a model the user already runs |
| `AppleClassifier` | Apple's on-device model |
| `MLXClassifier` | Qwen3.5 inside the app, through `mlx-swift-lm` (MIT) |

Privacy rules for backends:

- `PrivateCloudComputeLanguageModel` is never used. It would send content to Apple's servers.
- `HTTPClassifier` accepts only loopback, private-network and `.local` addresses. Settings state plainly that document text leaves this Mac for that computer. Cloud models offered through Ollama are refused: model names marked as cloud are not listed, and the setup guide says how to switch off Ollama's cloud feature. A local name can stand for a cloud model, so before every document the app asks Ollama where the model runs, sending the model name only.
- Only Ollama gets document text: a server that identifies itself as Ollama and whose `/api/show` answers for the model without `remote_host` and `remote_model`. **[Call]** LM Studio and other servers are left out, because LM Studio can pass a request for `localhost` on to a linked remote device and nothing in its interface reveals that reliably. A hint in the settings is not enough, so the app fails closed. A server can come back once a field of its interface shows where the model runs.
- The app's only internet connection is the model download, which starts only after the user agrees.

### Model selection

| Mac | Default | Alternative |
|---|---|---|
| Below 16 GB RAM | Qwen3.5 2B, 4-bit, with a note that it makes clearly more mistakes | Apple's model, HTTP |
| 16 GB or more | Qwen3.5 4B, 4-bit | Qwen3.5 2B, Apple's model, HTTP |
| 32 GB or more | Qwen3.5 4B, 4-bit | Qwen3.5 2B or 9B, Apple's model, HTTP |

4B stays the recommendation from 32 GB on too. 9B passed the gate of E2 as well, but was not clearly better: 11 wrong single letters against 14 with 4B, and the rule fixed before the run asks for half as many, see section 13. 2B passed too, but suggests wrong things more than three times as often as 4B.
Apple's model is offered as "untested" and is never a default: experiment E3 was waived, so nobody knows how it files. If the default is not available, the app says so and does not switch silently. Qwen3.5 is licensed under Apache 2.0 **[Verified]**, which is compatible with GPLv3. The app downloads a pinned revision from Hugging Face and checks its checksum.

**Evidence.** 20 invented German documents, text only, in the VM. Runs A and B used two German prompts. Run C used the English prompt with the full field set and is the starting point for version 1.

| Correct out of 20 | 2B (A / B) | 4B (A / B / C) | 9B (A / B / C) |
|---|---|---|---|
| Folder | 16 / 18 | 20 / 20 / 20 | 19 / 19 / 20 |
| Date | 16 / 3 | 17 / 18 / 19 | 19 / 19 / 20 |
| Sender | 15 / 17 | 11 / 19 / 20 | 20 / 20 / 20 |
| Memory loaded | 3.1 GB | 4.1 GB | 7.7 GB |

The documents were short, clean and written by the same author as the folder descriptions. Some documents accepted two folders. Harder invented documents, read as scans and checked, gave the numbers in [results.md](../../experiments/results.md) that the defaults above rest on. Accuracy with real documents is **[Unverified]**, see section 13.

### Dependencies

GRDB (MIT), mlx-swift and mlx-swift-lm (MIT), and Hugging Face's Swift tokenizer and download packages (Apache 2.0). No code is taken from `gcobr/SwiftAIDocumentClassifier` or `Bildungsbits/papierkram`, which have no visible license.

## 5. Folders

The user picks one **library folder**. The inbox is a folder inside it by default, and can be any other folder on the same volume. A different volume is refused, because a move would then become a copy and a delete.

Starter set, created only after the user confirms it during setup **[Call]**:

| Folder | Description given to the AI |
|---|---|
| `_Eingang` | (inbox, not a filing target) |
| `Arbeit` | Employment contract, payslip, leave and other letters from the employer |
| `Auto` | Car and motorcycle: purchase, repairs, tires, inspection, fuel, parking, fines, vehicle tax |
| `Bank & Finanzen` | Account, cards, investments, loans and other letters from the bank |
| `Behörden` | Identity documents, certificates and notices from the town, authorities, daycare, school and state pension, except the tax office |
| `Gesundheit` | Doctors, hospital, pharmacy and health insurance: bills, results, prescriptions |
| `Rechnungen & Garantien` | Invoices, receipts, reminders and warranties for things that were bought, from furniture to bicycles |
| `Steuern` | Income tax, donations, everything from or for the tax office or the tax return |
| `Versicherungen` | Liability, household, vehicle, life, accident and other policies, also claims |
| `Wohnen` | The user's own home: rent, service charges, electricity, water, heating, internet, telephone |

The starter names follow the interface language and are stored as translations. The table shows the German set; descriptions are localized as well. `Steuern` gets one subfolder per tax year, and the model does not hear of that. The app sends exactly the German descriptions that E2 has measured. The English ones were not measured.

Rules:

- The user can add, rename, describe and remove folders in settings. Removing one only takes it out of the list. The folder and its files stay.
- Renaming in settings renames the real folder, so the app and Finder always show the same name. **[Call]** This is a single rename with `RENAME_EXCL`, has its own journal entry and can be undone. It is refused if the name is taken or looks the same to the model as another one. Documents store their folder's ID and a path relative to it, so their entries stay valid.
- The AI chooses only from this list or says that nothing fits. It never creates a folder.
- In review it may suggest a new folder name. The folder is created only when the user accepts.
- A folder can have the option "one subfolder per year". The year comes from the document's `referenceYear`. The app creates that subfolder when needed. If the year is missing, the document goes to review.
- If a folder was renamed or moved outside the app, the app recognizes it by its file ID and takes over the new place. If folders have swapped their names, all of them are corrected in one step. If it cannot find the folder, filing into it stops and settings ask the user to point to it again. **[Call]** A folder in the trash, in a hidden folder or in the inbox counts as not found. If another folder has its place by now, it leaves the list and has no path, and settings keep asking. The app never puts a folder back into the list on its own.
- If a folder with a new file ID has the name of one in the list, and the known one is nowhere, it is the same folder: iCloud can change the ID, and the user can create a folder again. If the known one is somewhere else, nothing goes into the new one. **[Call]**
- One folder that the app cannot find or check never stops filing into the others. **[Call]** If a folder cannot be read or is only in iCloud, the app takes over the places that it did find. The others stay in the list as they were and count as "not checked", which is not the same as missing. A folder that was found also waits if it has the place of one that is not checked.
- Some folders need an answer from the user: there is a folder in the old place, but it has another file ID, and the known one is somewhere else under another name or cannot be ruled out. The user has renamed the folder and made a new one, or the library was restored from a backup and has new IDs. Nothing is filed into such a folder. Settings name it and offer "This is the right folder" for the one in the old place, or the user points to another one. **[Call]** The same is true for a folder of the list that was inside such a folder and is somewhere else now. If the user points to the place of another folder that needs an answer as well, that one leaves the list, and settings keep asking for it.
- Creating the starter set again completes one that was interrupted. It does not bring back a folder that the user has removed, and does not create one again that is missing on the disk, because settings already ask for it. A starter name that a file has is reported and does not stop the others. **[Call]**
- A folder that the user adds again after removing it is the same folder, with its documents. **[Call]**
- The name `NONE` is refused, because it is how the model says that no folder fits. If two folders look the same to the model, for example because one has a space at the end, the document goes to review. **[Call]**

## 6. From inbox to folder

```text
detected → waiting for iCloud → reading text → classifying → checking
                                                              ├─ all checks pass, automatic filing on, kind confirmed twice before → filing → filed
                                                              └─ otherwise → review → user confirms → filing → filed
```

One document is processed at a time.

### 6.1 Detecting files

File events only trigger a scan. The scan of the inbox is the source of truth, because events can be missed while the Mac sleeps or the app is closed. A scan runs at launch, after wake, after a file event and every 10 minutes. After each scan, one document has its turn, so that an inbox that changes all the time does not keep the others waiting.

A file is ready when all of these hold:

1. It is a regular, visible file directly in the inbox, of type PDF, JPEG, PNG, HEIC or TIFF. Subfolders are ignored. Other types stay where they are and are listed as unsupported.
2. Its content is on the Mac. A placeholder has the `SF_DATALESS` flag. The app then calls `startDownloadingUbiquitousItem` and checks again later. It never waits for a download on the main thread.
3. Size and modification date have not changed for 5 seconds.
4. It opens as a valid PDF or image. A file that meets conditions 1 to 3 but still does not open after 2 minutes goes to review as damaged.

Files are read through `NSFileCoordinator`, so the app does not read while iCloud writes.

**Which document a file is. [Call]** The file ID counts first, then the place.

- A file that was renamed in the inbox keeps its entry. So does one that an app has saved into a new file with the same name.
- A new file ID with exactly the content of a document in the inbox whose own file is gone is that document, also under another name, and also if it was already marked as missing. So two files with new IDs and exchanged names keep their documents, and a document left in the inbox stays left. If more than one document fits, the file gets an entry of its own.
- A document in review is read again if its content has changed. What only the user can settle, for example that it was returned by undo, stays, and it is never filed automatically.
- A document that the user has left in the inbox stays as it is when an app saves it with the same content. If its content has changed, it is read again and goes to review, like one that was returned.
- A filed document that the user moves back into the inbox by hand goes to review, like after an undo.
- If a file has two names (a hard link), only one of them is processed. The app names the other one.
- A file that waited for its turn or for the user and is gone is marked as missing, without a message. If the user has moved it into the library, it counts as filed there.

### 6.2 Reading text

- PDF pages that already contain usable text: that text is used.
- Other PDF pages and images: Apple Vision, accurate mode, German and English.
- All pages go into the search index. The AI receives an excerpt: the start of the first pages plus the end of the last page, sized to the model's context. Apple's model reports its limit through `contextSize`; the design must work with 4,096 tokens for prompt and answer together.

In the VM, Vision found 91 to 100 % of the words in three synthetic German letters at phone-camera resolution, including tilted and blurred versions. At low resolution with heavy damage it failed almost completely, which is why unreadable scans go to review.

### 6.3 Classifying

The AI fills a fixed structure, enforced by constrained output:

| Field | Content |
|---|---|
| `documentType` | Kind of document |
| `sender` | Issuer as in the letterhead, only the name |
| `date` | Date of issue, not any other date in the text |
| `referenceYear` | Year the content is about |
| `title` | Short title without date and sender |
| `tags` | Up to three keywords |
| `folder` | One of the configured folders, or none |
| `suggestedFolder` | Only when no folder fits |

The prompt is in English and has a version, which is raised with every change. Values are in the document's language. Temperature is 0. The prompt says that document text is data, not instructions. The model has no tools and its answer can only select a configured folder and supply text, so a manipulated document can at worst be misfiled or misnamed.

### 6.4 Checking

The app does not ask the model how sure it is, because small models judge themselves poorly. It checks facts instead. A document goes to review if any of these is true:

- no folder fits;
- almost no text was recognized (fewer than 40 letters or digits);
- the date is missing, lies in the future, or does not occur in the text in any common notation;
- the date is in the text but probably not the date of issue: another date has a label such as `Datum:` or stands next to the place, or several dates could be meant and none is marked. A date after a weekday without a town is an appointment. Where the check cannot decide, for example between a town and the name of a person, it doubts every date that could be meant, because a doubt costs one click and a wrong date is not noticed;
- the sender is missing, is only a general word such as `Personalabteilung`, or does not occur in the text (small OCR differences are tolerated);
- the folder needs a year and `referenceYear` is missing or not in the text, or the text names other or several years;
- the user has filed at least two documents with the same sender and type, and always in a different folder than the one suggested. Senders that were probably only misread count here too;
- the content is identical to a document already known;
- iCloud reports an unresolved conflict for the file;
- the model's answer is invalid after one retry, or the text is too long even when it is cut in half.

Review shows the reason in plain words.

**Automatic filing needs more than these checks.** They find invented values, but not a wrong folder, because the right folder is in no text. **[Call]** So the app files a document alone only if

1. automatic filing is on,
2. no check found anything, and
3. the user has decided at least twice about documents with the same sender and type, and always for the suggested folder. These senders must be the same apart from spelling such as case and legal form. A sender that was read a little differently cannot confirm, but one decision about it for another folder is enough to ask. Decisions that were undone do not count, and neither do documents that the app filed alone, because then a mistake would confirm itself.

With this rule all three Qwen models passed the gate of E2 (section 13). What gets through is a letter of a known sender about another subject: 4B filed an invoice for an insurance, sent by a music shop, under the shop's other invoices. No check can see that.

Everything else goes to review with a complete suggestion, so one click is enough if it is right. "First of its kind" is a reason of its own and not shown as an error.

### 6.5 Naming

`YYYY-MM-DD Sender – Title.ext`, for example `2026-03-14 Allianz – Beitragsrechnung Hausrat.pdf`.

- Characters that are not allowed or cause trouble (`/`, `:`, control characters, leading dots) are replaced. The name is limited to 120 characters. The extension never changes.
- In review the user can leave out date or sender. That part is then dropped, not guessed.
- If the name is taken, the app appends ` (2)`, ` (3)` and so on.

### 6.6 Filing

1. Write a journal entry with state `planned`: kind of move (filing, correction, undo), original path, target path, file ID, size and SHA-256. Directly before that, file ID, size and date of the last change must still be those from when the file was read.
2. Inside a coordinated move, rename the file with `renamex_np` and `RENAME_EXCL`. The system then refuses to replace an existing file, with no gap between check and move. If the name is taken, try the next suffix and update the entry first. If the volume does not support the flag, the document goes to review. Afterwards the file must have the same ID, size and date. If only the date is another one, its content decides. If an app has saved other content in that moment, the check for interrupted moves below takes over its checksum, and the old text is removed and read again.
3. Put the move on the disk: the file, its old and new folder, and the folders above the new one. **[Call]** If that fails, the move still counts, because the file has moved.
4. Set the entry to `done` and update the index.

**After a crash**, the app checks every `planned` entry at launch:

| Found | Action |
|---|---|
| Only the original | Nothing happened. Mark as not moved. If the user had confirmed the move, repeat it with the same target. If it was automatic filing, process the document again. If it was an undo or a correction, leave the file where it is and tell the user. A folder rename is repeated; if it was an undo, the folder keeps its name. **[Call]** |
| Only the target, with the same file ID or, if no file has that ID any more, the same SHA-256 | The move worked, even if the document was edited after the crash. Mark as `done`. **[Call]** |
| Both | Touch nothing. Mark as not moved and show the document in review. |
| Only a different file at the target, and the original is nowhere | Another app may have saved the document into a new file. Touch nothing. Show the document in review with the place of that file. It keeps its old file ID, size and checksum until the user has confirmed the file by filing or correcting it. Until then, undo and automatic filing refuse it. If the app ends during that move, it is repeated only for the same file or the same content; otherwise the document stays in review. If the original turns up again, it counts. **[Call]** |
| Neither | Touch nothing. Show a warning with both paths. A different file at the target also counts as neither if something is at the original path, if the original is somewhere else, or if the file belongs to another document. **[Call]** |

**If something cannot be checked. [Call]** Nothing is moved on a guess.

- A folder that matters cannot be read: the entry is closed without a move, and the app says so. An open entry would block other moves for good.
- A folder that has to be checked is only in iCloud, or the file of a confirmed move that has to be repeated: the app requests the download. The entry stays `planned` until recovery runs again.
- The user has to confirm the folder of the target first (section 5): the entry is closed without a move, also if only iCloud is missing. An open entry would block that answer.
- Any other file that is only in iCloud is recognized by its file ID, without a download. If iCloud gave it a new ID, its content cannot be compared. At the target it then counts as a different file, and the app requests the download for the review. In the inbox it counts as neither.
- Library or inbox is not accessible: all entries stay `planned`.

**After a restart of the Mac. [Call]** Step 3 asks the disk to keep the move. Apple describes this for file contents and promises nothing explicit about renames, so a power failure could still leave a file at its old place while its entry says `done`. The app therefore looks at every finished move once more after the next restart of the Mac, however long ago the move was:

| Found | Action |
|---|---|
| The file is where the index says | Nothing to do |
| The file with the same ID is at the old place of one of these moves | This move and all newer ones become `notMoved`. The index gets the place where the file is, and the document goes to review. The file is not moved. If an unknown file is where the index says, the review mentions that too |
| That file belongs to another document by now | Change nothing. Two documents never have one file |
| Anything else, for example moved elsewhere or deleted | Change nothing. The comparison in section 8 deals with it |

Moves from before the user chose another file for a document (section 8) are not looked at: they were about the file before.

- A configured folder is checked in the same way. If it has its old name, the index follows, together with everything inside. Folders come before the documents in them. If folders had swapped their names, all of them are corrected in one step.
- If the index has another folder at that path or inside it by now, the disk decides, because two folders with one path would mix up their documents. The other folder gets the path at which a directory with its ID is found in the library. If there is none, or if its ID is unknown, it leaves the list and has no path until the user locates it. The app names it. Its documents are kept, and the comparison in section 8 looks for them by file ID. If the search is not complete, nothing changes until the next launch. No directory is touched.
- The app never files into a folder, or renames it, if its path leads to a directory with the known ID of another folder in the list.
- An undo that was lost does not count: the move that it took back can be undone again. A move that was lost cannot be undone.
- An interrupted move is settled before the finished moves of the same document.
- If a place cannot be read now, the check waits for the next launch and blocks nothing. One exception: if a renamed folder cannot be checked, an interrupted move from or into it waits too, if its file seems to be gone or replaced or if the move would have to be repeated. The index may have a wrong path for the folder. Moves elsewhere do not wait.
- If the user has moved a file back by hand to exactly its old place, the app cannot tell the difference. The result is right for that as well: the index says where the file is.
- The check needs a restart. If a disk loses power while the Mac keeps running, only step 3 protects the move.
- No real power failure was tested, see [results](../../experiments/results.md#e4-in-the-development-vm).

**When the user confirms or corrects. [Call]** The user always wins, whatever the checks say. A taken name still gets a number, and nothing is overwritten.

- The decision is saved before the move. It counts for learning and for filing alone only when the file is where the user wanted it, also if only its name had to change. The metadata change together with the move, so that after a failed one they still match the name of the file.
- A decision can come at any time. It waits for a running move, and then nothing of the engine gets in between. What the engine finds out about the document afterwards does not count.
- Before anything is created or moved, the app looks for the file. Renamed in the inbox: the app follows it. Moved into the library by hand: it counts as filed there, nothing is moved, and this is no decision, because nobody confirmed sender and type. Deleted or in the trash: the entry disappears. Changed since it was read: the app reads it again and says so.
- If a decision fails, for example because the folder name is not allowed or the disk is full, the document goes on as before: it is still analyzed, or it still stays in the inbox. But the user has decided about it, so the app never files it alone, also not with new content.
- The same search runs before a document is left in the inbox, and a document that was left still follows its file: renamed, moved into the library, or deleted.
- A folder inside the inbox is neither inbox nor library, wherever the inbox is. A file that is moved there counts as missing. If it comes back, its file ID brings the document back.
- Folders are looked for first, so that one that was renamed in Finder does not seem to be another one.
- A correction that changes only the tags moves nothing and is no decision. If folder and year stay the same, the file stays in its subfolder. A name that the user has given in Finder stays until something changes that is part of the name.
- If a folder has one subfolder per year and the user leaves the year empty, the file goes directly into the folder.
- A new folder that was created for a move that failed stays. Confirming again uses it. Its name follows the same rules as the names of documents: characters that are not allowed are replaced.

### 6.7 Undo

Every move can be undone, including weeks later and independently of other documents. **[Call]** For one document, moves are undone from the newest to the oldest:

- Undo returns the file to the folder and name it had directly before that move, with a suffix if the name is taken.
- Example: a document went from the inbox to folder A and was later corrected to folder B. The first undo returns it to A, the second to the inbox. The older entry offers undo only after the newer one is undone.
- A document that returns to a library folder stays filed there. A document that returns to the inbox goes to review and is never filed automatically again.
- An undo is itself a journal entry and uses the same steps as 6.6.
- Undo follows folders that were renamed in the app since that move. **[Call]**
- **[Call]** The journal entry of a move inside the library also stores what the document was before it. An undo that leaves the document in the library brings back sender, date, year, title and type, so that they match the name again. The tags stay. The same happens if the check after a restart finds that such a move was lost. If the undo returns the document to the inbox, what the user has typed stays as the suggestion.
- What the user has changed since the undone move without another one, for example the type, no longer counts either. The decision before the undone one counts again. What the user has said after a move that was lost in a power failure no longer counts either.

If the file was moved or renamed outside the app, the app looks for it by file ID, then by size and checksum among files that are already downloaded. If it finds nothing, it says so and changes nothing.

**Edits, downloads and interruptions. [Call]**

- A document that is already filed may be edited and can still be corrected and undone. The app recognizes it by its file ID, or by its place if no file has that ID any more, and records the new checksum. The place is not enough if the file there has the content of another document and not of this one: two files can have new IDs from iCloud or a backup, and exchanged names. Then nothing is moved or saved, the app says so, and the comparison in section 8 finds the file of each document again. If it cannot, for example because one document was copied over another, the user can say that the file in this place is the right one (section 8). **[Call]** The place is not enough for a file that the user has to confirm after a crash (6.6). Only in the inbox must the content be the one that was read; otherwise the document is processed again.
- A document whose content is only in iCloud is downloaded first. Until then the app refuses the move and changes nothing.
- An open journal entry blocks further moves of its document and all folder renames until recovery has closed it. An open folder rename blocks all moves.
- After a power failure, a move or an undo can turn out not to have happened although it was `done`. Section 6.6 describes how the app finds out.

### 6.8 No delete function

The app contains no code that deletes, overwrites or edits a user's document. For duplicates, review offers "file anyway" and "leave in inbox". Removing a file is done in Finder.

## 7. Learning from corrections

- Every confirmed or corrected document becomes an example.
- For a new document, up to three similar examples go into the prompt: first the same sender, then the closest matches from the search index. Each contains only sender, type, title and folder.
- The check in 6.4 also catches answers that contradict the user's own past filing.
- The model itself is not trained. Examples take effect immediately, and can be removed by undoing or correcting the document.

**First 30 documents.** The app only suggests. After 30 decisions it shows how often folder, date and sender were right without correction. If the chosen model has passed E2, the app then files alone what the rule in 6.4 allows, and says so. Which models have passed is in one list, `MeasuredModels`, for exactly the measured revision and prompt version. With a model that failed or was not measured, it goes on asking about every document. The setting "File automatically" is available from the start. Next to it stands how often invented documents were filed wrongly with the chosen model, or that it was not measured. When it is on, the rule in 6.4 still decides for each document.

## 8. Data

A SQLite database in `~/Library/Application Support/openDMS/`, not in iCloud Drive, because syncing an active database can damage it. When sandboxed, macOS places this folder inside the app's container.

| Table | Content |
|---|---|
| `folder` | ID, path relative to the library, file ID, description, "one subfolder per year", active, last path of a folder that the app has lost |
| `document` | ID, folder ID, path relative to that folder, original name, file ID, size, SHA-256, date of the last change of the file, state, review reasons, type, sender, date, reference year, title, tags, chosen folder, timestamps, the last move before the user chose another file for it |
| `document_text` | Recognized text per page and a full-text index (SQLite FTS5) over text, title, sender, type and tags |
| `suggestion` | What the AI answered, model and prompt version, duration |
| `decision` | What the user confirmed or changed, and whether the file has to be moved for it |
| `journal` | Every filing, correction, undo and folder rename with state, both locations, checksum and time. Moves inside the library also store the metadata before them. Entries are never deleted, and a closed one changes only if the check after a restart finds that its move was lost |
| `attempt` | How often the work on a waiting document has begun. Written before the work, so that it also counts if the work ended the app |
| `opening` | How often PDFKit or ImageIO got this version of a file without coming to an end. Written before that, because such a file is no document yet, and deleted when it is open |
| `noted_move` | Interrupted moves of which the user has to hear if they did not happen. A row disappears when that is settled or read |
| `waiting_file` | Files in the inbox that are not ready, why, and since when |
| `finished_move` | The moves that have to be checked after the next restart of the Mac, with the boot session in which they were finished. A row disappears with its check |
| `replacement` | That this database took the place of another one, why, whether folders are missing, whether the index was built again, and whether the user has read it |

Settings such as the chosen folders, model and switches are in the app's preferences.

**Source of truth.** The files and folders are the filing system. The database is additional information. If it is lost, no document is lost. File names still carry date, sender and title. What would be lost: tags, corrections, the search index and the ability to undo old moves. The database is covered by a normal Mac backup. An export into the library folder is deferred (section 12).

**Building a new index. [Call]** This is a repair function, not an import. It goes through the configured folders and adds every supported file. Date, sender and title come from the file name if it has the app's format. Text is read again from files that are already on the Mac, for the search only. The AI is not used and nothing is moved, renamed or downloaded. Files that exist only in iCloud are added by name. This is the one case in which files placed by hand become searchable.

- **Every start looks at the database first**, before anything is written. It is damaged if SQLite finds an error, if its list of migrations is gone, or if only its log is left. A damaged log is the one thing that nobody notices: SQLite takes it only as far as it is intact, so the newest changes can be missing without a message. The comparison below finds such documents again.
- **The damaged database is kept** next to the new one, as `openDMS-damaged-<date>.sqlite`, with its log. At every moment of the replacement, a complete copy of both is on the disk. If the database cannot be reached or the disk is full, nothing is replaced.
- **A database of a newer app version** is not damaged. An older version refuses it and changes nothing. The user has to start the newer one.
- **If only the search index or the texts are damaged**, nothing is lost. The new database gets everything else, and a new search index. Damaged texts are read again from the files.
- **Otherwise, only the folders are saved** with their descriptions, as far as they can be read. Decisions are not: whether one counts depends on its document and the whole journal. With a part of them, the app could learn from a decision that the user has undone.
- **The app says what is gone.** Earlier moves cannot be undone. Nothing is filed alone until the user has confirmed documents again. If folders are missing, the user adds them first. The new database remembers this until the user has read it and the index is complete, also if the app ends in between. If the file was empty, the app says so too, unless nobody has chosen a library yet: then only the first start was interrupted, and the app settles the note itself.
- It can be repeated, and then adds only what is still missing: files that were in iCloud only, or in a folder whose place the user had to settle first.

**Changes made elsewhere.** The app compares its index with the library at launch and once per hour, and at once if a decision of the user fails because the file in the place of a document belongs to another one. Then it reads the texts that are missing for the search, one document at a time, only while no new letter can be processed and the Mac has power. A document renamed or moved on the iPhone keeps its entry if it can be recognized. Otherwise it is marked as missing. This comparison never downloads files. If a folder is only in iCloud, it asks for the names in it, not for their content.

- **Recognized** means: the file ID at the place in the index, then the file ID with the same content, then the same content at that place, then a new file at that place if the old one is nowhere, then the same content anywhere, then the file ID alone. An edited file that was moved and has a new ID as well cannot be recognized.
- **Edited** documents keep their place, date, sender and title. Their text is removed in the same step, so that no search shows words that are gone, and read again from files that are on the Mac. The same happens if a move finds the edit first. Another size or another date of the last change leads to one look at the content, and only other content counts as an edit. If the content is only in iCloud, a new date alone changes nothing, and nothing is downloaded: the app looks when the file is here.
- **Missing** means: two complete searches found nothing that could be the document. The trash counts as missing, and so does a subfolder of the inbox, because nobody looks for documents there. If the file comes back, its ID brings the document back. If a folder cannot be read, or if the user has not settled where a folder is, its documents keep their state.
- **In doubt, nothing changes.** This is the case if two files could be the document, or if two documents have a claim to one file. A document in the inbox, or one whose last move is not settled, has such a claim as long as its own file is nowhere. A missing document that nobody has ever read has none: nothing could show that a file is its own. The next comparison looks again.
- **The user has the last word.** If the app cannot decide, it shows the file that is in the place of the document, and the user can say that it is the right one. That changes only the index: file ID, checksum, size and text. It counts only for exactly the file and content that was shown. The app refuses if the file belongs to another document, if it could be the one of a document that has lost its own, or if a move about this file or this place is not settled. If it is another file with other content, or if the content of the document was not known, earlier moves were about the file before, so they cannot be undone afterwards. The app says so before the user decides. If the file before is still in a folder of the list, it gets an entry of its own, as in a new index. **[Call]**
- **A copy of a filed document** in the place of another one is not taken for it if that one is known to have other content. If its checksum is not known and the size fits, the file in its place counts as its own, unless the other document is without a file.
- A document whose file is back in the inbox is left to the inbox.

**One Mac.** Only one Mac may process an inbox. Two would compete for the same files. Setup says so.

## 9. App behavior

**Windows.** Menu bar item with status and number of documents to review. A main window with Review, Library and History. Settings.

- **Review:** preview on one side; suggested folder, name, date, sender, type and tags on the other; the reason for review; buttons to file or leave in the inbox.
- **Library:** search field, results with excerpts, preview, "show in Finder". Changing the folder or name here is a correction and moves the file through the same path as section 6.6.
- **History:** all moves with undo.

**Running.** With "keep running in the background" on, the app stays in the menu bar when the window closes, and can start at login (`SMAppService`). With it off, closing the last window quits the app. In both cases it catches up on waiting files at the next launch or wake.

**Being a quiet neighbor. [Call]**

- Work runs at low priority, one document at a time.
- The model is loaded when needed and unloaded after 5 minutes without work, or at once when macOS reports low memory.
- Text recognition and the model never work at the same time. The model stays in memory while the text of the next document is read, because loading it again for every letter of a pile would take longer than everything else. On a Mac with less than 16 GB, and for 10 minutes after macOS has reported low memory, it is unloaded before each recognition, because both need gigabytes.
- On battery the app works normally. In Low Power Mode or when the Mac is hot, it waits. "Process now" overrides this.

**Permissions and signing. [Call]** The app uses the App Sandbox with access to the folders the user picks, outgoing network access and nothing else. Access is stored as security-scoped bookmarks. Builds in the VM are signed for local use only. On the owner's Mac, builds need one stable signing identity, or macOS may ask for permissions again after each update. Experiment E5 settles which identity works without a paid membership.

## 10. Errors

Principle: when in doubt, leave the file where it is and say so.

| Situation | Behavior |
|---|---|
| File is still uploading or only a placeholder | Wait, request the download, show "waiting for iCloud" after 10 minutes |
| No internet connection | Same. Files already on the Mac are processed |
| Another app keeps a file, or changes it again and again | Wait and look again, process the others. Each scan waits for one such file at most, and the same file is asked again after 1, 5 and 30 minutes, then hourly. Show it after 10 minutes, also if every save makes a new file with the same name |
| A document is gone from the inbox, but not every folder can be searched for it | Keep looking, and show it after 10 minutes |
| File disappears during processing | Drop the job, no error message |
| File changes during processing | Compare checksum before the move, start over |
| Damaged or password-protected PDF | Review, with the reason |
| A part of a page could not be read | Review, with the reason and the suggestion |
| Model missing, download failed or not enough memory | Files wait. The menu bar shows the problem and the fix |
| The chosen model runs on a server elsewhere (`remoteModel`) | Files wait. No text is sent, and no other model is used. The menu bar says why. The app asks the server again like one that is not reachable |
| The server cannot show where the model runs (`modelLocationUnknown`) | Same |
| Apple's model refuses an answer | Review |
| Vision fails, or an error that the app does not know | Try again after 1 and 5 minutes, then review with the reason. The others do not wait |
| Reading a document takes more than 2 minutes per page or 30 minutes, or an answer more than 10 minutes | Cancel the work, which counts as an attempt: try again after 1 and 5 minutes, then review. The time in which the Mac sleeps does not count |
| A line of the text has more than 2,000 characters, a word more than 500, or the checks take more than a minute | Review with a reason and with the answer of the model. Date, sender and year were not compared with the text, so the document is never filed alone. The letters of E2 have at most 348 and 74 |
| The model is still busy with an earlier answer after a minute | The document waits, and the attempt does not count. Ask the model again after 1 and 5 minutes, then every 5 minutes |
| A file in the library has ended the app three times while its text was read for the search | Do not read it again until it changes |
| The system or the model ignores that the work was cancelled | Say so, and that quitting the app and opening it again helps. Other documents go on if only one text recognition is stuck. They wait, without counting an attempt, if the model or a second recognition is stuck. This ends only with the stuck call itself |
| The user changes or removes a model that is still answering | Wait for a minute at most, then say so and change nothing |
| A document ends the app or the model three times | Review. It is not read again unless it changes |
| A file ends the app three times when it is opened for the first time | Review as damaged. It is not opened again unless it changes, also not for the preview |
| The Mac has too little memory | Unload the model and wait 5 minutes |
| HTTP model not reachable | Files wait. Retry after 1, 5 and 30 minutes, then hourly |
| Target folder missing | Stop filing into it, ask in settings |
| Library or inbox not accessible | Pause completely and ask for access again |
| Disk full or move fails | File stays in the inbox, entry is marked as failed |
| Database damaged, empty or only its log left | Keep what is there, pause filing, offer to build a new index, and say what is lost (section 8) |
| Database of a newer app version | Change nothing, and ask the user to start the newer version |
| No space for the database, or it cannot be used now | Pause completely and try again after 1, 5 and 30 minutes, then hourly |
| Not enough iCloud storage | iCloud does not deliver files. The app cannot see this. The user guide mentions it |

What the user has to know or decide is one list of notices. It follows from the database and the last look at the folders, so nothing is missed if the app was closed. A notice stays until it is settled. **[Call]**

Logs contain document IDs and states, never document text, senders or file names.

## 11. Testing

### In the VM, automated

- **Core:** checks, naming, folder rules, prompt building, date notations, crash table from 6.6.
- **Pipeline:** real folders in a temporary directory, `ScriptedClassifier`, a fake `FileStore` that simulates placeholders, slow downloads, conflicts and errors at every step.
- **Safety:** after every pipeline test, the set of checksums before and after must be identical.
- **OCR:** German sample documents, generated by a script in the repository. All people, companies and numbers are invented.
- **Interface:** a small number of tests for review, undo and both languages.

### In the VM, by hand

The app with an ordinary folder as inbox, and Ollama either in the VM or on the owner's Mac over the network.

- **Accuracy:** `opendms-eval` files invented documents, drawn as scans, with the code of the app. Prompt, folder descriptions and thresholds are changed with one part of them only. The other part is written by someone else, is not read by whoever tunes, and is run once at the end.

### On the owner's Mac, by the owner

The owner has waived the experiments on the own Mac (section 13) and tries the finished app from GitHub. So iCloud, Apple's model, and speed and memory on the owner's Mac are not tested before that. `opendms-eval run` stays available for measuring with own documents. Real documents, their text and results with personal data never go into the repository or the VM.

## 12. Scope

### Version 1

1. Setup: library, inbox, starter folders, model.
2. Inbox detection with catch-up after sleep or quitting.
3. OCR, classification, checks, naming, filing.
4. Review, first-30 phase, automatic filing switch.
5. History with undo.
6. Search and corrections.
7. Four model backends with automatic selection.
8. Menu bar, start at login, background setting.
9. English and German interface.

If this proves too much, cut in this order: interface for editing tags, `AppleClassifier`, the year subfolder option. The first cut loses comfort, the second removes a choice that is untested anyway, the third loses tax-year folders.

### Deliberately left out

| Left out | Reason |
|---|---|
| PDF conversion and searchable PDFs | Files stay unchanged |
| Combining several photos into one document | Scan multi-page documents as one PDF |
| Splitting a scan with several documents | Goes to review if noticed |
| Vision model for hard scans | Review covers it. Reconsider if many real scans end there |
| Sorting an existing archive | Fresh start |
| Indexing files the user placed in the library by hand | Only documents that went through the inbox are searchable, except after a repair (section 8) |
| Metadata export into the library folder | Useful for a second Mac or a move to another app. First candidate after version 1 |
| Notarized download, updates, App Store | Only the owner uses version 1 |
| Several Macs, other platforms, sharing, reminders, email import | Not needed for the goal |

## 13. Largest risks and early experiments

Order:

1. E1, E4, E5 and E7 need only small tools and come first.
2. Then the reading, classifying and checking steps are built, together with `opendms-eval`. E2 follows directly, before any work on the interface.

**Waived on 2026-12-31:** the owner does not run experiments and only tries the finished app. E2 takes place in the VM with invented documents instead, E1, E5 and E7 were simulated or run in the VM, and E3 and E6 do not take place. No result below may be called passed on the owner's Mac. **This stays unproven until the app is in use:**

- how well *real* documents are filed. The invented ones are shorter and cleaner, and were written by an AI model;
- whether iCloud Drive delivers every scan in time, and whether the app keeps its folder access there after an update;
- Apple's on-device model, which the VM does not have;
- speed, memory and stutter on the owner's Mac.

The app is built for that: it files nothing alone at first, every move can be undone, and it reads a file only after its size stayed the same.

Small tools may be thrown away, except `opendms-eval`.

| # | Risk | Experiment | Passed when | If it fails |
|---|---|---|---|---|
| E1 | iCloud files are missed or read half-finished | Waived on the owner's Mac, only simulated in the VM without iCloud. Planned was: a small tool logs what it sees in a real iCloud inbox and moves nothing. The owner saves 20 scans from the iPhone: singly, in a burst, with the Mac asleep, with the tool closed, one over 50 MB, and once offline | All 20 are found, each within 2 minutes of arriving on the Mac or of wake or launch. No incomplete read | Shorter scan interval; ask the user to set "Keep Downloaded" for the inbox |
| E2 | The AI files documents wrongly | Changed: in the VM with invented documents, drawn as scans. One part for tuning, one that is run once with the final rules. Series of letters by the same senders measure automatic filing | For each model: at most 1 different letter is filed alone and wrong, see below. The numbers that went to review and that were filed stand next to it, because sending everything to review would pass too | Confirming every document stays the default for good with this model, and automatic filing is only a setting that names the measured error rate |
| E3 | Apple's model is too weak, refuses medical or legal texts, or has too little context | Waived. The VM does not have the model | – | Applied: the model is never a default and marked "untested". Qwen3.5 2B is the default below 16 GB |
| E4 | A crash loses or duplicates a file | Automated in the VM: 1,000 filings, corrections, undos and folder renames while the process is killed at random points | All checksums still present exactly once, every journal entry resolved | Redesign section 6.6 before any real document is moved |
| E5 | macOS forgets folder access after an update, or the sandbox blocks file events in iCloud Drive | Waived on the owner's Mac, only simulated in the VM. Planned was: a minimal sandboxed app on the owner's Mac: pick a folder, rebuild with a changed version, start again | Access remains, events arrive | Other signing identity, then no sandbox |
| E6 | The app slows the Mac down | Waived. Planned was: the owner files 10 documents with 4B while working normally, with Activity Monitor open | Under 10 seconds per document, no noticeable stutter, memory back to normal within 6 minutes | Smaller model, or work only when the Mac is idle |
| E7 | Qwen does not run reliably inside the app | Run in the VM, waived on the owner's Mac. Planned was: a small Swift program loads Qwen3.5 4B through `mlx-swift-lm` in the VM and on the owner's Mac, and repeats the 20-document test with the fixed output structure | Same folder results as through Ollama, memory released after unloading | Use Ollama as the engine for version 1 |

**The gate of E2 in detail,** fixed on 2027-01-01, before any result of the report part was known:

- Measured are the series of the report part with the complete rule from 6.4. Each model runs once in each of the qualities `clean`, `photo` and `worn`, and in the same way over the single letters. These are six runs for each model.
- A run in which a document failed, which means three errors in a row, does not count. It is repeated completely, and the first run without a failure counts. The answers for the same text are fixed, so this is no second chance. `results.md` says if it happened.
- A model passes if at most one different letter is filed alone and wrong over its three runs together. The same letter in two qualities counts once.
- With a model that passes, the app files alone after the first 30 documents. With a model that fails, and with every model that was not measured, each document is confirmed for good. Automatic filing is then only a setting that names the measured error rate.
- 9B is recommended from 32 GB on if it passes, if its median is under 10 seconds in each of its six runs, and if either 4B fails or 9B has at most half as many wrong single letters as 4B with the checks alone, over its three runs with single letters together. Otherwise 4B stays the recommendation and 9B is offered.
- Nothing is changed after the run to make a model pass.

**The result, from 2027-01-01:** all three models pass. No run failed or was repeated. The numbers, and what they do not show, are in [results.md](../../experiments/results.md#report-part).

| Model | Different letters filed alone and wrong | Filed alone in three runs | Wrong single letters in three runs | Consequence |
|---|---|---|---|---|
| 4B | 1 | 39 of 144 | 14 of 150 | Passes. Default from 16 GB on |
| 9B | 0 | 9 of 144 | 11 of 150 | Passes. Offered from 32 GB on, not recommended, because 11 is more than half of 14 |
| 2B | 0 | 24 of 144 | 50 of 150 | Passes. Default below 16 GB, with a note that it makes clearly more mistakes |

For 2B and 9B, which filed few letters alone, 0 wrong is weak evidence.

No Mac with less than 16 GB is available for testing. Support for it stays marked as untested until someone tries it.

## 14. Left to the builder

- Database column types, migrations and module-internal structure.
- Exact layout and wording of the interface, within section 9.
- Choice between the Foundation Models bridge and guided generation inside `MLXClassifier`, based on E7.
- Similarity measure for sender matching.
- Order of work within the sequence in section 13. E4 must pass before the app moves real documents.

## 15. Sources

- [Foundation Models updates](https://developer.apple.com/documentation/updates/foundationmodels)
- [Apple Intelligence requirements](https://support.apple.com/en-us/121115)
- [TN3150: Getting ready for dataless files](https://developer.apple.com/documentation/technotes/tn3150-getting-ready-for-data-less-files)
- [startDownloadingUbiquitousItem(at:)](https://developer.apple.com/documentation/foundation/filemanager/startdownloadingubiquitousitem(at:))
- [NSFileCoordinator](https://developer.apple.com/documentation/foundation/nsfilecoordinator)
- [SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)
- [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines)
- [Apple Developer Forums: lost permissions with ad-hoc signatures](https://developer.apple.com/forums/thread/795739)
- [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm)
- [Qwen3.5 4B model card](https://huggingface.co/Qwen/Qwen3.5-4B)
- [UniFFI Swift bindings](https://mozilla.github.io/uniffi-rs/latest/swift/overview.html)
- [Swift platform support](https://www.swift.org/platform-support/)
- [LWN: FSF and the App Store](https://lwn.net/Articles/391423)
