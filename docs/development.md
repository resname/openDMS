# Development

## Requirements

- Apple silicon Mac with macOS 27 and Xcode 27.3
- Apple's Metal toolchain: `xcodebuild -downloadComponent MetalToolchain`
  (check with `xcrun metal --version`)
- XcodeGen 2.49.1 or later: `brew install xcodegen`

## Packages

| Package | Content | Built with |
|---|---|---|
| `Packages/OpenDMS` | core, platform layer, sample documents | `swift build`, `swift test` |
| `Packages/OpenDMSMLX` | MLX classifier, `opendms-eval` | `xcodebuild`, because of the Metal shaders |

Run the commands from the repository root.

```bash
swift test --package-path Packages/OpenDMS
```

```bash
cd Packages/OpenDMSMLX && xcodebuild build -scheme opendms-eval -configuration Release \
  -destination 'platform=macOS' -derivedDataPath ../../.build/xcode -skipMacroValidation -skipPackagePluginValidation
```

The tool is then at `.build/xcode/Build/Products/Release/opendms-eval`. MLX loads
its shaders from `mlx-swift_Cmlx.bundle` in the same folder, so keep the two
together when copying the tool.

Dependencies are pinned with `exact:`, and both `Package.resolved` files are
committed. Licenses must be MIT, BSD or Apache 2.0.

## Evaluation tool

```bash
.build/xcode/Build/Products/Release/opendms-eval samples --model 4b --repeat 3
```

This classifies the 20 invented documents with Qwen3.5 (`2b`, `4b` or `9b`) and prints
counts, times and memory. It asks before it downloads a model. Models are stored in
`~/Library/Application Support/openDMS/Models`, or in the folder given with `--models`.
Delete that folder to get the space back.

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
