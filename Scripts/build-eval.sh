#!/bin/bash
# Builds opendms-eval in Release, signs it and packs it with its resource bundles
# into dist/opendms-eval.zip, for running it on another Mac.
#
# Fails if the result contains paths of this machine or does not start after unpacking.
#
# EVAL_SIGNING_IDENTITY overrides the identity. With "-" (ad hoc) the zip gets
# another name. The tool then runs too, but macOS treats every build as a new program.
set -euo pipefail

identity="${EVAL_SIGNING_IDENTITY:-openDMS Local Signing}"
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/.build/eval"
dist="$root/dist"
derived="$work/derived"
products="$derived/Build/Products/Release"
stage="$work/stage/opendms-eval"

suffix=""
if [[ $identity == "-" ]]; then suffix="-adhoc-test-only"; fi
zip="$dist/opendms-eval$suffix.zip"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

rm -rf "$work/stage" "$work/check"
mkdir -p "$stage" "$dist"
rm -f "$zip"

echo "Building (the first time takes several minutes)"
# The path maps keep the folder names of this machine out of the binary. Since the package
# has tests, Xcode would also measure code coverage, which slows the tool down and makes it
# write a file into the current folder.
if ! (cd "$root/Packages/OpenDMSMLX" && xcodebuild build -scheme opendms-eval -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$derived" \
    -skipMacroValidation -skipPackagePluginValidation \
    CLANG_COVERAGE_MAPPING=NO \
    OTHER_CFLAGS="\$(inherited) -ffile-prefix-map=$root=." \
    OTHER_SWIFT_FLAGS="\$(inherited) -file-prefix-map $root=." \
    > "$work/build.log" 2>&1); then
    grep -E 'error:' "$work/build.log" >&2 || true
    fail "The build failed. Log: $work/build.log"
fi

cp "$products/opendms-eval" "$stage/"
# MLX loads its shaders from mlx-swift_Cmlx.bundle, and the samples are in
# OpenDMS_OpenDMSSamples.bundle. All bundles have to stay next to the tool.
for bundle in "$products"/*.bundle; do ditto "$bundle" "$stage/$(basename "$bundle")"; done
[[ -f $stage/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib ]] || fail "The MLX shaders are missing."

# Debug symbols name the object files of this machine.
strip -S "$stage/opendms-eval" 2>/dev/null
if grep -rqaF -e "$root" -e "$HOME" "$stage"; then
    fail "The result contains paths of this machine: $(grep -rlaF -e "$root" -e "$HOME" "$stage")"
fi

echo "Signing with \"$identity\" (macOS may ask for permission to use the key)"
codesign --force --timestamp=none --identifier io.github.resname.opendms.eval --sign "$identity" "$stage/opendms-eval"

ditto -c -k --norsrc --noextattr --keepParent "$stage" "$zip"

# Unpack it again as a check that the signature survives and the tool starts.
mkdir -p "$work/check"
ditto -x -k "$zip" "$work/check"
codesign --verify --strict "$work/check/opendms-eval/opendms-eval"
# Without the documents the tool still starts and prints its help.
for file in "$root"/Packages/OpenDMS/Sources/OpenDMSSamples/Resources/*.json; do
    cmp -s "$file" "$work/check/opendms-eval/OpenDMS_OpenDMSSamples.bundle/Contents/Resources/$(basename "$file")" \
        || fail "OpenDMS_OpenDMSSamples.bundle in the zip lacks $(basename "$file") or has an old one."
done
(cd / && "$work/check/opendms-eval/opendms-eval" --help > /dev/null) || fail "The unpacked tool does not start."

echo "Created $zip"
