import Foundation

public struct HLSKey: Equatable, Sendable {
    public var method: String          // NONE, AES-128, SAMPLE-AES
    public var uri: URL?
    public var iv: [UInt8]?            // nil = use the segment's media sequence number
}

public struct HLSSegment: Equatable, Sendable {
    public var url: URL
    public var duration: Double
    public var sequence: Int
    public var key: HLSKey?
    /// Optional `#EXT-X-BYTERANGE` (length, offset).
    public var byteRange: (length: Int64, offset: Int64?)?

    public static func == (a: HLSSegment, b: HLSSegment) -> Bool {
        a.url == b.url && a.duration == b.duration && a.sequence == b.sequence && a.key == b.key
            && a.byteRange?.length == b.byteRange?.length && a.byteRange?.offset == b.byteRange?.offset
    }
}

public struct HLSVariant: Equatable, Sendable {
    public var url: URL
    public var bandwidth: Int
    public var resolution: String?
    public var codecs: String?
    /// URL of an alternate audio rendition, when audio is not muxed into the video.
    public var audioURL: URL?

    public var label: String {
        let res = resolution ?? "?"
        return "\(res) · \(bandwidth / 1000) kbps"
    }
}

public struct HLSMediaPlaylist: Sendable {
    public var segments: [HLSSegment]
    /// `#EXT-X-MAP` initialization section (fMP4 streams), if any.
    public var initSection: URL?
    public var isLive: Bool
    public var totalDuration: Double { segments.reduce(0) { $0 + $1.duration } }
}

public enum HLSPlaylist {
    public enum Kind {
        case master([HLSVariant])
        case media(HLSMediaPlaylist)
    }

    public enum ParseError: Error, Equatable {
        case notAPlaylist
        case unsupportedEncryption(String)
    }

    public static func parse(_ text: String, baseURL: URL) throws -> Kind {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first?.hasPrefix("#EXTM3U") == true else { throw ParseError.notAPlaylist }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            return .master(parseMaster(lines, baseURL: baseURL))
        }
        return .media(try parseMedia(lines, baseURL: baseURL))
    }

    // MARK: Master

    private static func parseMaster(_ lines: [String], baseURL: URL) -> [HLSVariant] {
        var audioGroups: [String: URL] = [:]
        for l in lines where l.hasPrefix("#EXT-X-MEDIA:") {
            let a = attributes(String(l.dropFirst("#EXT-X-MEDIA:".count)))
            guard a["TYPE"] == "AUDIO", let g = a["GROUP-ID"], let u = a["URI"],
                  let url = URL(string: u, relativeTo: baseURL)?.absoluteURL else { continue }
            if audioGroups[g] == nil || a["DEFAULT"] == "YES" { audioGroups[g] = url }
        }
        var out: [HLSVariant] = []
        var i = 0
        while i < lines.count {
            let l = lines[i]
            if l.hasPrefix("#EXT-X-STREAM-INF:") {
                let a = attributes(String(l.dropFirst("#EXT-X-STREAM-INF:".count)))
                var j = i + 1
                while j < lines.count, lines[j].hasPrefix("#") { j += 1 }
                if j < lines.count, let url = URL(string: lines[j], relativeTo: baseURL)?.absoluteURL {
                    out.append(HLSVariant(url: url,
                                          bandwidth: Int(a["BANDWIDTH"] ?? "") ?? 0,
                                          resolution: a["RESOLUTION"], codecs: a["CODECS"],
                                          audioURL: a["AUDIO"].flatMap { audioGroups[$0] }))
                }
                i = j
            }
            i += 1
        }
        return out.sorted { $0.bandwidth > $1.bandwidth }
    }

    // MARK: Media

    private static func parseMedia(_ lines: [String], baseURL: URL) throws -> HLSMediaPlaylist {
        var segments: [HLSSegment] = []
        var sequence = 0
        var key: HLSKey?
        var duration = 0.0
        var byteRange: (Int64, Int64?)?
        var lastRangeEnd: Int64 = 0
        var initSection: URL?
        var ended = false

        for l in lines {
            if l.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(l.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if l.hasPrefix("#EXTINF:") {
                let v = l.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                duration = Double(v) ?? 0
            } else if l.hasPrefix("#EXT-X-KEY:") {
                let a = attributes(String(l.dropFirst("#EXT-X-KEY:".count)))
                let method = a["METHOD"] ?? "NONE"
                if method == "NONE" { key = nil; continue }
                guard method == "AES-128" else { throw ParseError.unsupportedEncryption(method) }
                key = HLSKey(method: method,
                             uri: a["URI"].flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL },
                             iv: a["IV"].flatMap(parseHex))
            } else if l.hasPrefix("#EXT-X-MAP:") {
                let a = attributes(String(l.dropFirst("#EXT-X-MAP:".count)))
                initSection = a["URI"].flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            } else if l.hasPrefix("#EXT-X-BYTERANGE:") {
                let parts = l.dropFirst("#EXT-X-BYTERANGE:".count).split(separator: "@")
                if let len = Int64(parts[0]) {
                    let off = parts.count > 1 ? Int64(parts[1]) : nil
                    byteRange = (len, off)
                }
            } else if l.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if !l.hasPrefix("#") {
                guard let url = URL(string: l, relativeTo: baseURL)?.absoluteURL else { continue }
                var seg = HLSSegment(url: url, duration: duration, sequence: sequence, key: key)
                if let br = byteRange {
                    let off = br.1 ?? lastRangeEnd
                    seg.byteRange = (br.0, off)
                    lastRangeEnd = off + br.0
                }
                segments.append(seg)
                sequence += 1
                duration = 0
                byteRange = nil
            }
        }
        return HLSMediaPlaylist(segments: segments, initSection: initSection, isLive: !ended)
    }

    // MARK: Attribute lists

    /// Parses `KEY=value,KEY2="quoted, value"` pairs.
    static func attributes(_ s: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = "", value = "", inKey = true, inQuotes = false
        func flush() {
            if !key.isEmpty { result[key.trimmingCharacters(in: .whitespaces)] = value }
            key = ""; value = ""; inKey = true
        }
        for ch in s {
            if inKey {
                if ch == "=" { inKey = false } else { key.append(ch) }
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                flush()
            } else {
                value.append(ch)
            }
        }
        flush()
        return result
    }

    static func parseHex(_ s: String) -> [UInt8]? {
        var hex = s
        if hex.lowercased().hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return bytes
    }
}
