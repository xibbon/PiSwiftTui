import Foundation

/// Retain the source lines so repeated frames can reuse the decorated array.
struct ZoneLinesCache {
    private var source: [String]?
    private var decorated: [String]?

    mutating func clear() {
        source = nil
        decorated = nil
    }

    mutating func lines(for base: [String], start: String, end: String) -> [String] {
        guard !base.isEmpty else { return base }
        if let source, let decorated, source.count == base.count {
            let sameStorage = source.withUnsafeBufferPointer { old in
                base.withUnsafeBufferPointer { new in
                    old.baseAddress == new.baseAddress
                }
            }
            if sameStorage || source.elementsEqual(base) { return decorated }
        }

        var zoned = base
        zoned[0] = start + zoned[0]
        zoned[zoned.count - 1] = end + zoned[zoned.count - 1]
        source = base
        decorated = zoned
        return zoned
    }
}
