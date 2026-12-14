import Foundation

enum HTTPHelpers {
    /// Parses `Content-Range: bytes 0-0/12345`. Returns the total size, or nil if unknown.
    static func totalSize(fromContentRange value: String) -> Int64? {
        guard let slash = value.lastIndex(of: "/") else { return nil }
        return Int64(value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    /// Extracts a file name from `Content-Disposition`, preferring RFC 5987 `filename*`.
    static func fileName(fromContentDisposition value: String) -> String? {
        var plain: String?
        for part in value.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard kv.count == 2 else { continue }
            let key = kv[0].lowercased()
            var val = kv[1]
            if key == "filename*" {
                if let r = val.range(of: "''") { val = String(val[r.upperBound...]) }
                if let decoded = val.removingPercentEncoding, !decoded.isEmpty {
                    return sanitize(decoded)
                }
            } else if key == "filename" {
                val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !val.isEmpty { plain = val }
            }
        }
        return plain.map(sanitize)
    }

    static func fileName(for url: URL) -> String {
        let last = url.lastPathComponent
        if last.isEmpty || last == "/" { return "download" }
        return sanitize(last.removingPercentEncoding ?? last)
    }

    static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:\0")
        let cleaned = name.components(separatedBy: bad).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "." || trimmed == ".." ? "download" : trimmed
    }

    /// Stable 64-bit FNV-1a hash, used to name the state file of a URL.
    static func fnv1a(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 0x0000_0100_0000_01b3
        }
        return String(h, radix: 16)
    }
}
