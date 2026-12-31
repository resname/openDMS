import Foundation

/// Notices images that were cut off, for example by an interrupted copy. ImageIO reads them
/// without an error and leaves the rest of the picture blank.
enum ImageEnd {
    /// True only if the image itself is incomplete. What follows it, such as the film of a
    /// motion photo, does not matter. Always false for formats other than JPEG, PNG and HEIC.
    static func isMissing(in data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            if bytes.starts(with: [0xFF, 0xD8]) { return !hasEndOfJPEG(bytes) }
            if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return !hasEndOfPNG(bytes) }
            if name(in: bytes, at: 4) == "ftyp" { return !hasAllOfHEIC(bytes) }
            return false
        }
    }

    /// Goes from marker to marker. Skipping whole segments also skips the thumbnail in the
    /// camera data, which has an end marker of its own.
    private static func hasEndOfJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 2
        while position + 1 < bytes.count {
            // Between two markers lies the picture. It can take many megabytes.
            guard let start = bytes.baseAddress, let found = memchr(start + position, 0xFF, bytes.count - position)
            else { return false }
            position = UnsafeRawPointer(found) - start
            guard position + 1 < bytes.count else { return false }
            switch bytes[position + 1] {
            case 0xD9: return true
            case 0xFF: position += 1
            // A plain 0xFF in the picture, and markers without content.
            case 0x00, 0x01, 0xD0...0xD8: position += 2
            default:
                guard let length = number(in: bytes, at: position + 2, count: 2) else { return false }
                position += 2 + max(length, 2)
            }
        }
        return false
    }

    private static func hasEndOfPNG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 8
        while let length = number(in: bytes, at: position, count: 4), let name = name(in: bytes, at: position + 4) {
            if name == "IEND" { return true }
            position += length + 12
        }
        return false
    }

    /// The parts that make up the photo must be there completely.
    private static func hasAllOfHEIC(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 0, hasDescription = false
        while var length = number(in: bytes, at: position, count: 4), let name = name(in: bytes, at: position + 4) {
            if length == 0 { length = bytes.count - position }
            if length == 1 { length = number(in: bytes, at: position + 8, count: 8) ?? .max }
            let isComplete = length <= bytes.count - position
            if ["ftyp", "meta", "mdat"].contains(name), !isComplete { return false }
            if name == "meta" { hasDescription = true }
            // Anything else that does not fit is not part of the photo.
            guard isComplete, length >= 8 else { break }
            position += length
        }
        return hasDescription
    }

    /// Big-endian. `nil` beyond the end.
    private static func number(in bytes: UnsafeRawBufferPointer, at position: Int, count: Int) -> Int? {
        guard position <= bytes.count - count else { return nil }
        let value = bytes[position..<position + count].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int(clamping: value)
    }

    private static func name(in bytes: UnsafeRawBufferPointer, at position: Int) -> String? {
        guard position <= bytes.count - 4 else { return nil }
        return String(decoding: bytes[position..<position + 4], as: UTF8.self)
    }
}
