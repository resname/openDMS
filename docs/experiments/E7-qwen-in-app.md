# E7: Does Qwen run reliably inside the app?

## What it is for

openDMS will read your documents with the AI model Qwen, which runs inside the app on
your Mac. This test shows whether that works reliably on your Mac, how fast it is, and
whether the memory is free again afterwards. It uses a small command-line tool that
sorts 20 invented documents, three times in a row.

The tool does not look at your files. It only reads and writes its own folder for
models. It uses the internet once, to download the model from huggingface.co.

**Time:** about 15 minutes, plus the download of 3 GB.

## What you need

- The Mac with macOS 27, and about 4 GB of free disk space
- `opendms-eval.zip`

Your Mac may ask for confirmation in slightly different words than given here.

## Steps

1. Copy `opendms-eval.zip` to the **Downloads** folder and double-click it. A folder
   `opendms-eval` appears. Leave everything in it together: the tool needs the other
   items in the folder.
2. Open **Terminal** (in Applications → Utilities).
3. macOS blocks downloaded tools that it does not know. Copy this line into Terminal
   and press Return. It removes the block for this folder only and prints nothing:

   ```bash
   xattr -dr com.apple.quarantine ~/Downloads/opendms-eval
   ```

4. Close large apps you do not need. Then copy this line into Terminal and press
   Return:

   ```bash
   ~/Downloads/opendms-eval/opendms-eval samples --model 4b --repeat 3
   ```

   If macOS asks whether Terminal may access the Downloads folder, click **Allow**.
5. The tool shows where it stores models and asks **Download it from huggingface.co?**
   Type `y` and press Return. The line **Downloaded … %** counts up. If the download
   stops with an error, repeat step 4. It continues where it stopped.
6. Wait. **Run 1**, **Run 2** and **Run 3** appear one after the other. Each takes about
   a minute. The test is finished when a table with three rows appears.

## What to send back

- Everything the tool printed from the line `Model` to the end. It contains the type of
  your Mac's chip, its memory size and the macOS version, but no names and nothing from
  your documents.
- Anything that looked odd, for example a very slow Mac or an error message.

## Clean up

Keep everything if E2 is planned soon (see section 13 of the
[design](../superpowers/specs/2026-12-31-opendms-design.md#13-largest-risks-and-early-experiments)).
It uses the same model.

Otherwise:

1. Move `opendms-eval.zip` and the folder `opendms-eval` from Downloads to the Trash.
2. The model is in your Library. In Finder, choose Go → **Go to Folder…**, enter
   `~/Library/Application Support/openDMS` and move the folder `Models` to the Trash.
   It frees 3 GB once you empty the Trash.

## How to read the result

This part is for whoever evaluates the result.

| Column | Meaning |
|---|---|
| Folder | Documents with an accepted folder, out of all 20. For the 3 documents that fit nowhere, `NONE` is right |
| Date | Right date, out of 20. Where the document has none, an empty answer is right |
| Sender | The answer contains the expected name, out of 20. Where the document has none, an empty answer is right |
| Invalid | Answers that do not have the fixed structure. They count as wrong everywhere |
| Failed | Other errors, printed above the table. They count as wrong everywhere |
| Median s | Seconds per document |
| First s | Seconds for the first document, including loading the model |
| MB before, loaded, after | Memory of the tool before loading the model, with the model, and after unloading it. This is the number that Activity Monitor shows as memory |

Each run loads the model, classifies all documents and unloads the model. A document
with a wrong answer is printed above the table. That is harmless because all documents
are invented.

**Passed when** all of these hold in all three runs:

- Folder 20/20
- Invalid 0 and Failed 0
- *MB after* is at most 500 higher than *MB before* of run 1

Date and sender are not part of the criterion. With the same model and prompt in
Ollama, planning measured folder 20, date 19 and sender 20.

**Limits.** The documents are short, clean and invented. E7 says nothing about how well
real documents are filed; that is E2.
