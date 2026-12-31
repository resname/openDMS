#!/bin/bash
# Builds the probe app for experiments E1 and E5 in two versions, signs both with
# the same identity and creates dist/Probe-1.zip and dist/Probe-2.zip.
#
# Fails if the designated requirements of the two versions differ, because macOS
# would then treat version 2 as a different app and E5 would prove nothing.
#
# PROBE_SIGNING_IDENTITY overrides the identity. With "-" (ad hoc) the script only
# tests itself: the requirements differ by nature, and the zips get other names.
set -euo pipefail

identity="${PROBE_SIGNING_IDENTITY:-openDMS Local Signing}"
root=$(cd "$(dirname "$0")/.." && pwd)
probe="$root/Experiments/Probe"
work="$root/.build/probe"
dist="$root/dist"
sample_size=60000000

suffix=""
if [[ $identity == "-" ]]; then suffix="-adhoc-not-for-E5"; fi

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

rm -rf "$work/stage" "$work/check"
mkdir -p "$work" "$dist"
rm -f "$dist/Probe-1$suffix.zip" "$dist/Probe-2$suffix.zip"

xcodegen generate --quiet --spec "$probe/project.yml"

build() {
    local version=$1
    local app="$work/stage/Probe-$version/Probe.app"
    echo "Building version $version"
    if ! xcodebuild build -project "$probe/Probe.xcodeproj" -scheme Probe -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$work/derived" \
        MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$version" \
        CODE_SIGNING_ALLOWED=NO > "$work/build-$version.log" 2>&1; then
        grep -E 'error:' "$work/build-$version.log" >&2 || true
        fail "The build failed. Log: $work/build-$version.log"
    fi
    mkdir -p "$work/stage/Probe-$version"
    ditto "$work/derived/Build/Products/Release/Probe.app" "$app"
    [[ $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") == "$version" ]] \
        || fail "The app does not carry version $version."

    echo "Signing version $version with \"$identity\" (macOS may ask for permission to use the key)"
    codesign --force --timestamp=none --entitlements "$probe/Probe.entitlements" --sign "$identity" "$app"
    codesign --verify --strict "$app"
}

requirement() {
    codesign -d -r- "$1" 2>/dev/null
}

# A valid PDF of exactly $sample_size bytes: one page of text, then noise images
# that do not compress. The content is invented and always the same.
large_sample() {
    /usr/bin/python3 -I - "$1" "$sample_size" <<'PYTHON'
import random
import sys

path, size = sys.argv[1], int(sys.argv[2])
noise = random.Random(1)
side = 1400  # pixels; one image is 5.88 MB
objects = {}


def stream(entries, data):
    return b"<< %s /Length %d >>\nstream\n" % (entries, len(data)) + data + b"\nendstream"


text = b"BT /F1 24 Tf 72 720 Td (openDMS probe: large sample) Tj 0 -40 Td (Invented content. Safe to delete.) Tj ET"
objects[3] = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
objects[4] = stream(b"", text)
objects[5] = (b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R"
              b" /Resources << /Font << /F1 3 0 R >> >> >>")
pages = [5]
for page in range(size // (side * side * 3)):
    first = 6 + page * 3
    objects[first] = stream(
        b"/Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceRGB /BitsPerComponent 8"
        % (side, side), noise.randbytes(side * side * 3))
    objects[first + 1] = stream(b"", b"q 451 0 0 451 72 200 cm /I Do Q")
    objects[first + 2] = (b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents %d 0 R"
                          b" /Resources << /XObject << /I %d 0 R >> >> >>" % (first + 1, first))
    pages.append(first + 2)
objects[1] = b"<< /Type /Catalog /Pages 2 0 R >>"
objects[2] = b"<< /Type /Pages /Count %d /Kids [%s] >>" % (len(pages), b" ".join(b"%d 0 R" % p for p in pages))
padding = max(objects) + 1


def document(padding_length):
    objects[padding] = stream(b"", noise_padding[:padding_length])
    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for number in sorted(objects):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + objects[number] + b"\nendobj\n"
    table = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(offsets) + 1)
    out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(offsets) + 1, table)
    return out


noise_padding = noise.randbytes(side * side * 3)
# An unused object fills the file up. Two rounds, because its length has a length too.
length = size - len(document(0))
length -= len(document(length)) - size
data = document(length)
assert len(data) == size, len(data)
with open(path, "wb") as file:
    file.write(data)
PYTHON
}

pack() {
    local version=$1
    local zip="$dist/Probe-$version$suffix.zip"
    ditto -c -k --norsrc --noextattr --keepParent "$work/stage/Probe-$version" "$zip"
    # Unpack it again as a check that the signature survives.
    mkdir -p "$work/check"
    ditto -x -k "$zip" "$work/check"
    codesign --verify --strict "$work/check/Probe-$version/Probe.app"
    [[ $(requirement "$work/check/Probe-$version/Probe.app") == "$(requirement "$work/stage/Probe-$version/Probe.app")" ]] \
        || fail "The signature of version $version did not survive packing."
}

build 1
build 2

first=$(requirement "$work/stage/Probe-1/Probe.app")
second=$(requirement "$work/stage/Probe-2/Probe.app")
echo "Version 1: $first"
echo "Version 2: $second"
if [[ $identity == "-" ]]; then
    {
        echo "****************************************************************"
        echo "AD HOC SIGNATURE: requirement comparison SKIPPED."
        echo "These builds cannot be used for E5. macOS treats each as a new app."
        echo "****************************************************************"
    } >&2
elif [[ -z $first || $first != "$second" ]]; then
    fail "The designated requirements differ. No zips were made."
elif [[ $first == *cdhash* ]]; then
    fail "The requirement names one exact build, not the certificate. No zips were made."
fi

echo "Generating large-sample.pdf"
large_sample "$work/stage/Probe-1/large-sample.pdf"
pack 1
pack 2
[[ $(stat -f %z "$work/check/Probe-1/large-sample.pdf") == "$sample_size" ]] \
    || fail "large-sample.pdf has the wrong size after unpacking."

echo "Created $dist/Probe-1$suffix.zip and $dist/Probe-2$suffix.zip"
