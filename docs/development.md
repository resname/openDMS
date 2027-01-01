# Development

## Requirements

- Apple silicon Mac with macOS 27 and Xcode 27.3
- Apple's Metal toolchain: `xcodebuild -downloadComponent MetalToolchain`
  (check with `xcrun metal --version`)
- XcodeGen 2.49.1 or later: `brew install xcodegen`

## Packages

| Package | Content | Built with |
|---|---|---|
| `Packages/OpenDMS` | core, platform layer, sample documents, `opendms-crashtest` | `swift build`, `swift test` |
| `Packages/OpenDMSMLX` | MLX classifier, `opendms-eval` | `xcodebuild`, because of the Metal shaders |

Run the commands from the repository root.

```bash
swift test --package-path Packages/OpenDMS
```

```bash
(cd Packages/OpenDMSMLX && xcodebuild build -scheme opendms-eval -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ../../.build/xcode -skipMacroValidation -skipPackagePluginValidation \
  CLANG_COVERAGE_MAPPING=NO)
```

Without the last setting, the tool measures code coverage and is slower. The tool is then
at `.build/xcode/Build/Products/Release/opendms-eval`. When copying it, keep all
`.bundle` folders from the same place next to it: MLX loads its shaders from
`mlx-swift_Cmlx.bundle`, and the samples are in `OpenDMS_OpenDMSSamples.bundle`.

The tests of the tool need no model:

```bash
(cd Packages/OpenDMSMLX && xcodebuild test -scheme OpenDMSMLX-Package -destination 'platform=macOS' \
  -derivedDataPath ../../.build/xcode -skipMacroValidation -skipPackagePluginValidation)
```

Dependencies are pinned with `exact:`, and both `Package.resolved` files are
committed. Licenses must be MIT, BSD or Apache 2.0.

## Crash test (E4)

```bash
swift run --package-path Packages/OpenDMS -c release opendms-crashtest run --operations 1000 --seed 1
```

This moves 200 invented files at random in a temporary folder of its own, kills the process
that moves them hundreds of times and checks every file each time. It takes two to four minutes.
Run it with seeds 1 to 5 after every change to filing, undo, recovery, the store or the file
store.

| Exit status | Meaning |
|---|---|
| 0 | Nothing lost, duplicated or unresolved, and every fault point was interrupted |
| 1 | A defect. The folder is kept, and its path, the seed and the last steps are printed |
| 2 | No defect, but the run was too short to interrupt everything. Use more operations |

A seed gives the same files and the same decisions. What a worker gets done before a kill
after a random time depends on the machine, and everything after that can differ from run
to run. So a failure may need several attempts with the same seed, and the kept folder is
the better evidence.

## Evaluation tool

```bash
.build/xcode/Build/Products/Release/opendms-eval samples --model 4b --repeat 3
```

This classifies the 20 invented documents with Qwen3.5 (`2b`, `4b` or `9b`) and prints
counts, times and memory. It asks before it downloads a model. Models are stored in
`~/Library/Application Support/openDMS/Models`, or in the folder given with
`--models-folder`. Delete that folder to get the space back.

```bash
.build/xcode/Build/Products/Release/opendms-eval invented --part tuning --models 2b,4b
```

This draws harder invented documents as scans in the qualities `clean`, `photo`,
`worn` (some letters misread) and `poor` (unreadable),
and reads, classifies and checks them with the code of the app. It prints what the checks
alone would file, and what the complete rule for automatic filing would file after the
decisions of a simulated user. The documents are in
`Packages/OpenDMS/Sources/OpenDMSSamples/Resources/evaluation-<part>.json`:

- `tuning` is for finding out what goes wrong. `--details <file>` shows every document.
- `report` gives the numbers that count. Whoever changes the prompt, the folder
  descriptions or the thresholds must not read it, and runs it once at the end.
- `tuning-series` and `report-series` have several letters of each sender, some of which
  belong elsewhere. Only they say something about automatic filing.

After every change of the prompt, raise `PromptBuilder.version` and note the counts in
[results.md](experiments/results.md).

```bash
.build/xcode/Build/Products/Release/opendms-eval run <folder> --models 4b
```

This does the same with your own documents and only reads them. Each subfolder is named like
the folder that is right for its documents, or `_Review` if none fits. An optional
`folders.json` in the folder replaces the starter set:

```json
[{"name": "Steuern", "description": "Einkommensteuer, Finanzamt", "subfolderPerYear": true}]
```

The output has counts only. The file written with `--details` contains personal data.

```bash
Scripts/build-eval.sh
```

This builds, signs and packs the tool as `dist/opendms-eval.zip` for another Mac. With
`EVAL_SIGNING_IDENTITY=-` it signs ad hoc and gives the zip another name.

## Signing identity

```bash
Scripts/make-signing-identity.sh
```

This creates the self-signed certificate `openDMS Local Signing` in the login
keychain, or does nothing if it exists. macOS lists it as not trusted;
`codesign` works with it anyway.

The first time `codesign` uses the key, macOS asks for permission. Sign any
scratch file once from a terminal, enter the login password in the dialog and
choose "Always Allow":

```bash
cp /usr/bin/true /tmp/signing-check && codesign --force --sign "openDMS Local Signing" /tmp/signing-check
```

Alternatively, run this command yourself in a terminal. It allows Apple's tools, `codesign`
among them, to use the key without a dialog:

```bash
security set-key-partition-list -S apple-tool:,apple: -s ~/Library/Keychains/login.keychain-db
```

- It asks for the keychain password, normally the login password. Do not pass the password
  with `-k`: it would end up in the shell history.
- It applies to every signing key in that keychain. If you have others, prefer
  "Always Allow".

Either way, repeat the step if the identity is created again.

## Probe app (E1 and E5)

A throwaway app in `Experiments/Probe`. Its Xcode project is generated and not
committed.

```bash
Scripts/build-probe.sh
```

This builds versions 1 and 2, signs both with `openDMS Local Signing`, checks that
macOS will treat them as the same app, and creates `dist/Probe-1.zip` and
`dist/Probe-2.zip`. With `PROBE_SIGNING_IDENTITY=-` it signs ad hoc instead, only to
test the script.

```bash
xcodegen generate --spec Experiments/Probe/project.yml
xcodebuild test -project Experiments/Probe/Probe.xcodeproj -scheme Probe \
  -destination 'platform=macOS' -derivedDataPath .build/probe-tests
```

A debug build accepts `--folder <path>` instead of the folder panel.

## Documents

No code deletes, overwrites or edits a user's document.
`FileManager.removeItem`, `trashItem`, `replaceItem`, `moveItem`, `copyItem`
and `Data.write` are never called on a path in the library or inbox. The only
call that moves a document is `renamex_np` with `RENAME_EXCL`. Every move is
written to the journal first and can be undone.

Never commit passwords, personal data or real documents. Document content never
goes to a cloud AI service.
