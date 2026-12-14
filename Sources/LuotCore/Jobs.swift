import Foundation

/// A download request from a browser extension or the command line.
public struct DownloadJob: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case file, hls }

    public var id: String
    public var url: URL
    public var kind: Kind
    public var fileName: String?
    public var headers: [String: String]
    /// Page the link was found on, used as the Referer.
    public var pageURL: URL?
    public var createdAt: Date
    /// HLS only: carry on when some segments are missing on the server (404/410).
    public var skipMissing: Bool?

    public init(id: String = UUID().uuidString, url: URL, kind: Kind? = nil, fileName: String? = nil,
                headers: [String: String] = [:], pageURL: URL? = nil, createdAt: Date = Date(),
                skipMissing: Bool? = nil) {
        self.skipMissing = skipMissing
        self.id = id
        self.url = url
        self.kind = kind ?? (url.path.lowercased().hasSuffix(".m3u8") ? .hls : .file)
        self.fileName = fileName
        self.headers = headers
        self.pageURL = pageURL
        self.createdAt = createdAt
    }

    /// Headers to send with every request, including a Referer taken from the page URL.
    public var requestHeaders: [String: String] {
        var h = headers
        if h.keys.first(where: { $0.lowercased() == "referer" }) == nil, let p = pageURL {
            h["Referer"] = p.absoluteString
        }
        return h
    }
}

public struct JobStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case queued, running, done, failed }
    public var id: String
    public var state: State
    public var message: String?
    public var progress: Double?
    public var outputPath: String?

    public init(id: String, state: State, message: String? = nil, progress: Double? = nil, outputPath: String? = nil) {
        self.id = id
        self.state = state
        self.message = message
        self.progress = progress
        self.outputPath = outputPath
    }
}

/// File-based job queue shared by the native messaging host and the app/daemon.
/// Each job is one JSON file, so writers and readers never need a lock.
public struct JobQueue: Sendable {
    public let root: URL
    var pending: URL { root.appendingPathComponent("pending", isDirectory: true) }
    var status: URL { root.appendingPathComponent("status", isDirectory: true) }

    public static var defaultRoot: URL {
        if let custom = ProcessInfo.processInfo.environment["LUOT_JOBS_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Luot/jobs", isDirectory: true)
    }

    public init(root: URL = JobQueue.defaultRoot) {
        self.root = root
        try? FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: status, withIntermediateDirectories: true)
    }

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    public func enqueue(_ job: DownloadJob) throws {
        try encoder.encode(job).write(to: pending.appendingPathComponent("\(job.id).json"), options: .atomic)
        try setStatus(JobStatus(id: job.id, state: .queued))
    }

    /// Oldest job first. Does not remove it; call `finish` when handled.
    public func nextJob() -> DownloadJob? {
        let files = (try? FileManager.default.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(DownloadJob.self, from: Data(contentsOf: $0)) }
            .min { $0.createdAt < $1.createdAt }
    }

    public func finish(_ job: DownloadJob) {
        try? FileManager.default.removeItem(at: pending.appendingPathComponent("\(job.id).json"))
    }

    public func setStatus(_ s: JobStatus) throws {
        try encoder.encode(s).write(to: status.appendingPathComponent("\(s.id).json"), options: .atomic)
    }

    public func readStatus(id: String) -> JobStatus? {
        try? decoder.decode(JobStatus.self, from: Data(contentsOf: status.appendingPathComponent("\(id).json")))
    }
}

/// Runs a job to completion with the right engine. Returns the output file.
public enum JobRunner {
    /// `onWarning` receives a message such as "thiếu 14/775 mảnh" when a download finished with gaps.
    public static func run(_ job: DownloadJob, into directory: URL, connections: Int = 8,
                           onWarning: (@Sendable (String) -> Void)? = nil,
                           onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        switch job.kind {
        case .hls:
            let hls = HLSDownloader(playlistURL: job.url, directory: directory,
                                    headers: job.requestHeaders, concurrency: connections)
            hls.skipMissing = job.skipMissing ?? false
            let (media, _) = try await hls.mediaPlaylist(variant: 0)
            let name = job.fileName ?? job.url.deletingPathExtension().lastPathComponent
            let out = try await hls.download(media, fileName: name) { p in
                onProgress?(Double(p.completedSegments) / Double(max(1, p.totalSegments)))
            }
            let missing = hls.missingSegments
            if !missing.isEmpty { onWarning?("thiếu \(missing.count)/\(media.segments.count) mảnh (server trả 404), video có đoạn bị nhảy") }
            return out
        case .file:
            var opts = DownloadOptions()
            opts.maxConnections = connections
            opts.headers = job.requestHeaders
            let engine = DownloadEngine(url: job.url, directory: directory, options: opts)
            return try await withCheckedThrowingContinuation { cont in
                let once = Once()
                engine.onUpdate = { snap in
                    switch snap.status {
                    case .completed(let url):
                        if once.fire() { cont.resume(returning: url) }
                    case .failed(let msg):
                        if once.fire() { cont.resume(throwing: HLSError.decrypt(msg)) }
                    case .downloading:
                        if let t = snap.totalSize, t > 0 { onProgress?(Double(snap.downloaded) / Double(t)) }
                    default: break
                    }
                }
                engine.start()
            }
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}
