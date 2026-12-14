import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HLSProgress: Sendable {
    public var completedSegments: Int
    public var totalSegments: Int
    public var downloadedBytes: Int64
}

public enum HLSError: Error, CustomStringConvertible {
    case http(Int, URL)
    case live
    case empty
    case badKey(URL)
    case decrypt(String)

    public var description: String {
        switch self {
        case .http(let c, let u): return "HTTP \(c) khi tải \(u.lastPathComponent)"
        case .live: return "Đây là luồng phát trực tiếp (chưa kết thúc), chưa hỗ trợ tải."
        case .empty: return "Playlist không có mảnh nào."
        case .badKey(let u): return "Không lấy được khoá giải mã từ \(u.host ?? "")"
        case .decrypt(let m): return "Giải mã lỗi: \(m)"
        }
    }
}

/// Downloads an HLS stream: segments in parallel, AES-128 decryption, then concatenation
/// into one `.ts` (or `.mp4` for fMP4 streams). Finished segments are kept on disk, so a
/// cancelled download resumes without refetching them.
public final class HLSDownloader: @unchecked Sendable {
    public let playlistURL: URL
    public let directory: URL
    public var headers: [String: String]
    public var concurrency: Int
    public var maxRetries: Int
    /// When true, segments the server answers 404/410 for are skipped instead of failing the whole
    /// download. The output then has a gap there; `missingSegments` lists them (0-based).
    public var skipMissing = false
    private let missingLock = NSLock()
    private var _missing: [Int] = []
    public var missingSegments: [Int] { missingLock.lock(); defer { missingLock.unlock() }; return _missing.sorted() }
    private let session: URLSession

    public init(playlistURL: URL, directory: URL, headers: [String: String] = [:],
                concurrency: Int = 8, maxRetries: Int = 4) {
        self.playlistURL = playlistURL
        self.directory = directory
        self.headers = headers
        self.concurrency = max(1, concurrency)
        self.maxRetries = maxRetries
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = max(1, concurrency) + 2
        cfg.timeoutIntervalForRequest = 30
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg)
    }

    // MARK: Playlist fetching

    public func fetchPlaylist() async throws -> HLSPlaylist.Kind {
        try await Self.parseText(try await fetchText(playlistURL), base: playlistURL)
    }

    private static func parseText(_ text: String, base: URL) async throws -> HLSPlaylist.Kind {
        try HLSPlaylist.parse(text, baseURL: base)
    }

    func fetchText(_ url: URL) async throws -> String {
        let data = try await fetch(url, range: nil)
        return String(decoding: data, as: UTF8.self)
    }

    /// Resolves a master playlist to its media playlist for the chosen variant (0 = best).
    public func mediaPlaylist(variant index: Int = 0) async throws -> (HLSMediaPlaylist, HLSVariant?) {
        switch try await fetchPlaylist() {
        case .media(let m):
            return (m, nil)
        case .master(let variants):
            guard !variants.isEmpty else { throw HLSError.empty }
            let v = variants[min(max(0, index), variants.count - 1)]
            let text = try await fetchText(v.url)
            guard case .media(let m) = try HLSPlaylist.parse(text, baseURL: v.url) else { throw HLSError.empty }
            return (m, v)
        }
    }

    // MARK: Download

    /// Downloads and joins all segments. Returns the finished file.
    public func download(_ playlist: HLSMediaPlaylist, fileName: String,
                         progress: (@Sendable (HLSProgress) -> Void)? = nil) async throws -> URL {
        guard !playlist.segments.isEmpty else { throw HLSError.empty }
        if playlist.isLive { throw HLSError.live }

        let fm = FileManager.default
        let work = directory.appendingPathComponent(".\(HTTPHelpers.fnv1a(playlistURL.absoluteString)).hls", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        let counter = Counter(total: playlist.segments.count)
        let keys = KeyCache()
        let partFor: (Int) -> URL = { work.appendingPathComponent(String(format: "%06d.part", $0)) }

        // Count segments already on disk from an earlier run.
        for i in playlist.segments.indices where fm.fileExists(atPath: partFor(i).path) {
            let size = (try? fm.attributesOfItem(atPath: partFor(i).path)[.size] as? NSNumber)?.int64Value ?? 0
            await counter.add(bytes: size, segmentDone: true)
        }
        progress?(await counter.snapshot())

        var initURL: URL?
        if let initSection = playlist.initSection {
            let dest = work.appendingPathComponent("init.part")
            if !fm.fileExists(atPath: dest.path) {
                try await fetch(initSection, range: nil).write(to: dest, options: .atomic)
            }
            initURL = dest
        }

        // Children never throw: a throwing child would cancel its siblings, and cancelling an in-flight
        // URLSession request can hang on Linux. Instead the first error is kept, no new segments start,
        // and the error is rethrown once the running ones have finished.
        let failure = FailureBox()
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            let todo = playlist.segments.indices.filter { !fm.fileExists(atPath: partFor($0).path) }
            func launch() {
                guard next < todo.count else { return }
                let idx = todo[next]
                next += 1
                let seg = playlist.segments[idx]
                let dest = partFor(idx)
                group.addTask { [self] in
                  do {
                    var data: Data
                    do {
                        data = try await self.fetchWithRetry(seg.url, range: seg.byteRange)
                    } catch HLSError.http(let code, _) where self.skipMissing && (code == 404 || code == 410) {
                        self.recordMissing(idx)
                        try Data().write(to: dest, options: .atomic)
                        await counter.add(bytes: 0, segmentDone: true)
                        progress?(await counter.snapshot())
                        return
                    }
                    if let key = seg.key, key.method == "AES-128" {
                        let keyBytes = try await keys.key(for: key, using: self)
                        let iv = key.iv.map { Self.padIV($0) } ?? Self.ivFromSequence(seg.sequence)
                        do {
                            data = Data(try AES128.decryptCBC([UInt8](data), key: keyBytes, iv: iv))
                        } catch {
                            throw HLSError.decrypt("\(error)")
                        }
                    }
                    try data.write(to: dest, options: .atomic)
                    await counter.add(bytes: Int64(data.count), segmentDone: true)
                    progress?(await counter.snapshot())
                  } catch {
                    failure.set(error)
                  }
                }
            }
            for _ in 0..<min(concurrency, todo.count) { launch() }
            while await group.next() != nil { if failure.error == nil { launch() } }
        }
        if let e = failure.error { throw e }

        // Join in order.
        let ext = playlist.initSection != nil ? "mp4" : "ts"
        let base = (fileName as NSString).deletingPathExtension
        let finalName = (fileName as NSString).pathExtension.isEmpty ? "\(base).\(ext)" : fileName
        let joined = work.appendingPathComponent("joined.tmp")
        _ = fm.createFile(atPath: joined.path, contents: nil)
        let out = try FileHandle(forWritingTo: joined)
        defer { try? out.close() }
        for url in [initURL].compactMap({ $0 }) + playlist.segments.indices.map(partFor) {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try out.write(contentsOf: chunk)
            }
        }
        try out.close()

        var dest = directory.appendingPathComponent(HTTPHelpers.sanitize(finalName))
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            let b = (finalName as NSString).deletingPathExtension, e = (finalName as NSString).pathExtension
            dest = directory.appendingPathComponent("\(b) (\(n)).\(e)")
            n += 1
        }
        try fm.moveItem(at: joined, to: dest)
        try? fm.removeItem(at: work)
        return dest
    }

    private func recordMissing(_ idx: Int) {
        missingLock.lock()
        _missing.append(idx)
        missingLock.unlock()
    }

    // MARK: Networking

    func fetchWithRetry(_ url: URL, range: (length: Int64, offset: Int64?)?) async throws -> Data {
        var attempt = 0
        while true {
            do {
                return try await fetch(url, range: range)
            } catch {
                attempt += 1
                // A definite "not there" will not change on retry.
                if case HLSError.http(let code, _) = error, code == 404 || code == 410 || code == 403 { throw error }
                if attempt > maxRetries || error is CancellationError { throw error }
                try await Task.sleep(nanoseconds: UInt64(min(pow(2.0, Double(attempt - 1)), 15) * 1_000_000_000))
            }
        }
    }

    func fetch(_ url: URL, range: (length: Int64, offset: Int64?)?) async throws -> Data {
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let r = range {
            let start = r.offset ?? 0
            req.setValue("bytes=\(start)-\(start + r.length - 1)", forHTTPHeaderField: "Range")
        }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw HLSError.http(http.statusCode, url)
        }
        return data
    }

    // MARK: IV helpers

    static func ivFromSequence(_ seq: Int) -> [UInt8] {
        var iv = [UInt8](repeating: 0, count: 16)
        var s = UInt64(seq)
        for i in stride(from: 15, through: 8, by: -1) {
            iv[i] = UInt8(s & 0xFF)
            s >>= 8
        }
        return iv
    }

    static func padIV(_ iv: [UInt8]) -> [UInt8] {
        iv.count >= 16 ? Array(iv.suffix(16)) : [UInt8](repeating: 0, count: 16 - iv.count) + iv
    }
}

private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Error?
    func set(_ e: Error) { lock.lock(); if first == nil { first = e }; lock.unlock() }
    var error: Error? { lock.lock(); defer { lock.unlock() }; return first }
}

private actor Counter {
    let total: Int
    var done = 0
    var bytes: Int64 = 0
    init(total: Int) { self.total = total }
    func add(bytes b: Int64, segmentDone: Bool) {
        bytes += b
        if segmentDone { done += 1 }
    }
    func snapshot() -> HLSProgress { HLSProgress(completedSegments: done, totalSegments: total, downloadedBytes: bytes) }
}

private actor KeyCache {
    var cache: [URL: [UInt8]] = [:]
    func key(for k: HLSKey, using d: HLSDownloader) async throws -> [UInt8] {
        guard let uri = k.uri else { throw HLSError.decrypt("thiếu URI khoá") }
        if let c = cache[uri] { return c }
        let data = try await d.fetchWithRetry(uri, range: nil)
        guard data.count == 16 else { throw HLSError.badKey(uri) }
        cache[uri] = [UInt8](data)
        return cache[uri]!
    }
}
