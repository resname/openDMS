import CoreGraphics

/// Finds out whether a PDF page is a scan, without drawing it.
enum PageImages {
    /// The share of the visible page that images cover, up to 1. Strips and layers add up. A page
    /// with too many objects to look at counts as a scan, because nobody knows what the rest is.
    static func share(of page: CGPDFPage) -> Double {
        let visible = page.getBoxRect(.cropBox)
        guard visible.width > 0, visible.height > 0, let table = CGPDFOperatorTableCreate() else { return 0 }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in PageImages.state(info).save() }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in PageImages.state(info).restore() }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in PageImages.state(info).transform(scanner) }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in PageImages.state(info).drawObject(scanner) }
        // The end of an image that is part of the page description itself.
        CGPDFOperatorTableSetCallback(table, "EI") { _, info in PageImages.state(info).addImage() }

        let content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        let state = State(visible: visible, table: table, page: content)
        state.scan(content)
        return state.hasMoreObjects ? 1 : min(state.area / (visible.width * visible.height), 1)
    }

    private static func state(_ info: UnsafeMutableRawPointer?) -> State {
        Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
    }

    private final class State {
        private(set) var area = 0.0
        private(set) var hasMoreObjects = false
        private let visible: CGRect
        private let table: CGPDFOperatorTableRef
        private let page: CGPDFContentStreamRef
        private var matrix = CGAffineTransform.identity
        private var saved: [CGAffineTransform] = []
        private var depth = 0
        /// Enough for a scan in thin strips.
        private var objectsLeft = 10_000

        init(visible: CGRect, table: CGPDFOperatorTableRef, page: CGPDFContentStreamRef) {
            self.visible = visible
            self.table = table
            self.page = page
        }

        func scan(_ content: CGPDFContentStreamRef) {
            let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(self).toOpaque())
            defer { CGPDFScannerRelease(scanner) }
            CGPDFScannerScan(scanner)
        }

        func save() { saved.append(matrix) }
        func restore() { if let last = saved.popLast() { matrix = last } }

        func transform(_ scanner: CGPDFScannerRef) {
            var numbers: [CGPDFReal] = []
            for _ in 0..<6 {
                var number: CGPDFReal = 0
                guard CGPDFScannerPopNumber(scanner, &number) else { return }
                numbers.insert(number, at: 0)
            }
            matrix = Self.matrix(numbers).concatenating(matrix)
        }

        func addImage() {
            // Images fill the unit square.
            let covered = CGRect(x: 0, y: 0, width: 1, height: 1).applying(matrix).intersection(visible)
            if !covered.isNull { area += covered.width * covered.height }
        }

        func drawObject(_ scanner: CGPDFScannerRef) {
            hasMoreObjects = objectsLeft == 0
            guard !hasMoreObjects, !Task.isCancelled else { return CGPDFScannerStop(scanner) }
            objectsLeft -= 1
            let content = CGPDFScannerGetContentStream(scanner)
            var name: UnsafePointer<CChar>?, stream: CGPDFStreamRef?, kind: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name,
                  // Old forms leave their resources out. Then those of the page count.
                  let object = CGPDFContentStreamGetResource(content, "XObject", name)
                      ?? CGPDFContentStreamGetResource(page, "XObject", name),
                  CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let properties = CGPDFStreamGetDictionary(stream),
                  CGPDFDictionaryGetName(properties, "Subtype", &kind), let kind
            else { return }
            switch String(cString: kind) {
            case "Image": addImage()
            case "Form": drawForm(stream, properties, in: content)
            default: break
            }
        }

        /// A form is a page within a page. It could contain itself, so there are limits for the
        /// depth and for the number of objects.
        private func drawForm(_ stream: CGPDFStreamRef, _ properties: CGPDFDictionaryRef, in parent: CGPDFContentStreamRef) {
            guard depth < 8 else { return }
            let outside = (matrix, saved)
            depth += 1
            defer {
                depth -= 1
                (matrix, saved) = outside
            }
            var array: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(properties, "Matrix", &array), let array {
                var numbers = [CGPDFReal](repeating: 0, count: 6)
                if numbers.indices.allSatisfy({ CGPDFArrayGetNumber(array, $0, &numbers[$0]) }) {
                    matrix = Self.matrix(numbers).concatenating(matrix)
                }
            }
            var resources: CGPDFDictionaryRef?
            CGPDFDictionaryGetDictionary(properties, "Resources", &resources)
            let content = CGPDFContentStreamCreateWithStream(stream, resources ?? properties, parent)
            defer { CGPDFContentStreamRelease(content) }
            scan(content)
        }

        private static func matrix(_ n: [CGPDFReal]) -> CGAffineTransform {
            CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
        }
    }
}
