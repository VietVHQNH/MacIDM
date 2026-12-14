import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct DownloadOptions: Sendable {
    /// Maximum parallel connections for one file.
    public var maxConnections: Int = 8
    /// A segment is only split when each half would be at least this big.
    public var minSplitSize: Int64 = 512 * 1024
    /// Extra request headers, e.g. Cookie, Referer, User-Agent from the browser.
    public var headers: [String: String] = [:]
    /// Retries per segment before the whole download fails.
    public var maxRetries: Int = 5
    /// How often progress is written to disk, in seconds.
    public var saveInterval: TimeInterval = 2
    public var requestTimeout: TimeInterval = 30
    /// Bytes per second, 0 = unlimited.
    public var speedLimit: Int64 = 0

    public init() {}
}

/// Everything needed to resume a download, persisted next to the partial file.
public struct DownloadState: Codable, Sendable {
    public var url: URL
    public var fileName: String
    public var totalSize: Int64?
    public var acceptsRanges: Bool
    public var etag: String?
    public var lastModified: String?
    public var segments: [Segment]
}

public enum DownloadStatus: Equatable, Sendable {
    case idle, probing, downloading, paused
    case completed(URL)
    case failed(String)
}

public struct DownloadSnapshot: Sendable {
    public var status: DownloadStatus
    public var fileName: String?
    public var totalSize: Int64?
    public var downloaded: Int64
    public var activeConnections: Int
    public var segments: [Segment]
}

/// Downloads one URL with dynamic segmentation over HTTP Range requests.
///
/// All mutable state is touched only on `queue`, a serial OperationQueue that is
/// also the URLSession delegate queue, so no locks are needed.
public final class DownloadEngine: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public let url: URL
    public let directory: URL
    public let options: DownloadOptions
    /// Called on the engine's queue; hop to the main thread for UI work.
    public var onUpdate: ((DownloadSnapshot) -> Void)?

    private let queue: OperationQueue
    private var session: URLSession!
    private let planner: SegmentPlanner

    private var state: DownloadState?
    private var status: DownloadStatus = .idle
    private var active: [Int: Int] = [:]              // task id -> segment index
    private var tasks: [Int: URLSessionDataTask] = [:]
    private var cancelledByUs: Set<Int> = []
    private var probeTaskID: Int?
    private var retries: [Int: Int] = [:]             // segment index -> attempts
    private var lastError: String?
    private var file: FileHandle?
    private var lastSave = Date.distantPast
    private var lastNotify = Date.distantPast

    // Token bucket for the speed limiter.
    private var tokens: Double = 0
    private var lastRefill = Date()
    private var throttled = false

    private var stateURL: URL { directory.appendingPathComponent(".\(HTTPHelpers.fnv1a(url.absoluteString)).luot.json") }
    private var partURL: URL { directory.appendingPathComponent(".\(HTTPHelpers.fnv1a(url.absoluteString)).luotpart") }

    public init(url: URL, directory: URL, options: DownloadOptions = .init()) {
        self.url = url
        self.directory = directory
        self.options = options
        self.planner = SegmentPlanner(minSplitSize: options.minSplitSize)
        self.queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "luot.engine"
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = options.requestTimeout
        config.httpMaximumConnectionsPerHost = max(1, options.maxConnections) + 1
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    // MARK: Public control

    public func start() {
        queue.addOperation { [self] in
            switch status {
            case .idle, .paused, .failed: break
            default: return
            }
            if state == nil { state = loadState() }
            retries.removeAll()
            lastError = nil
            status = .probing
            notify(force: true)
            var req = makeRequest()
            req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let t = session.dataTask(with: req)
            probeTaskID = t.taskIdentifier
            tasks[t.taskIdentifier] = t
            t.resume()
        }
    }

    /// Stops all connections and saves progress so `start()` can resume later.
    public func pause(completion: (@Sendable () -> Void)? = nil) {
        queue.addOperation { [self] in
            if status == .downloading || status == .probing {
                stopAll()
                status = .paused
                saveState()
                closeFile()
                notify(force: true)
            }
            completion?()
        }
    }

    public func snapshot(_ handler: @escaping @Sendable (DownloadSnapshot) -> Void) {
        queue.addOperation { [self] in handler(makeSnapshot()) }
    }

    // MARK: Probe

    private func handleProbe(_ response: HTTPURLResponse) {
        let code = response.statusCode
        guard (200..<300).contains(code) || code == 416 else {
            return fail("Server trả về HTTP \(code)")
        }
        let acceptsRanges = code == 206
        var total: Int64?
        if acceptsRanges {
            total = header(response, "Content-Range").flatMap(HTTPHelpers.totalSize(fromContentRange:))
        } else if code != 416, response.expectedContentLength >= 0 {
            total = response.expectedContentLength
        }
        let etag = header(response, "ETag")
        let lastModified = header(response, "Last-Modified")
        let name = header(response, "Content-Disposition").flatMap(HTTPHelpers.fileName(fromContentDisposition:))
            ?? HTTPHelpers.fileName(for: response.url ?? url)

        let fm = FileManager.default
        if let old = state, acceptsRanges, old.acceptsRanges, old.totalSize == total, total != nil,
           old.etag == etag || old.etag == nil || etag == nil,
           fm.fileExists(atPath: partURL.path) {
            // Resume with the saved segments.
        } else {
            let end = (total ?? Int64.max) - 1
            state = DownloadState(url: url, fileName: name, totalSize: total, acceptsRanges: acceptsRanges && total != nil,
                                  etag: etag, lastModified: lastModified,
                                  segments: total == 0 ? [] : [Segment(start: 0, end: end)])
            try? fm.removeItem(at: partURL)
        }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: partURL.path) {
                _ = fm.createFile(atPath: partURL.path, contents: nil)
            }
            file = try FileHandle(forWritingTo: partURL)
        } catch {
            return fail("Không mở được file tạm: \(error.localizedDescription)")
        }
        status = .downloading
        saveState()
        notify(force: true)
        fillConnections()
    }

    // MARK: Scheduling

    private var connectionLimit: Int {
        guard let s = state, s.acceptsRanges else { return 1 }
        return max(1, options.maxConnections)
    }

    /// Gives every free connection slot some work, splitting segments as needed.
    private func fillConnections() {
        guard status == .downloading, state != nil else { return }
        while active.count < connectionLimit {
            let busy = Set(active.values)
            guard let idx = planner.nextAssignment(segments: &state!.segments, busy: busy) else { break }
            if !state!.acceptsRanges { state!.segments[idx].downloaded = 0 }
            launch(segment: idx)
        }
        checkCompletion()
    }

    private func launch(segment idx: Int) {
        guard let s = state else { return }
        let seg = s.segments[idx]
        var req = makeRequest()
        if s.acceptsRanges {
            req.setValue("bytes=\(seg.position)-\(seg.end)", forHTTPHeaderField: "Range")
            if let etag = s.etag, !etag.hasPrefix("W/") { req.setValue(etag, forHTTPHeaderField: "If-Range") }
        }
        let t = session.dataTask(with: req)
        active[t.taskIdentifier] = idx
        tasks[t.taskIdentifier] = t
        if throttled { t.suspend() }
        t.resume()
    }

    private func checkCompletion() {
        guard status == .downloading, active.isEmpty, let s = state,
              s.segments.allSatisfy(\.isComplete) else { return }
        closeFile()
        let fm = FileManager.default
        let dest = uniqueDestination(for: s.fileName)
        do {
            if let total = s.totalSize {
                let size = (try fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? -1
                guard size == total else { return fail("Kích thước file sai: \(size)/\(total)") }
            }
            try fm.moveItem(at: partURL, to: dest)
            try? fm.removeItem(at: stateURL)
            status = .completed(dest)
            notify(force: true)
            session.finishTasksAndInvalidate()
        } catch {
            fail("Không lưu được file: \(error.localizedDescription)")
        }
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                           didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        guard let http = response as? HTTPURLResponse else {
            lastError = "Phản hồi không phải HTTP"
            return completionHandler(.cancel)
        }
        if id == probeTaskID {
            probeTaskID = nil
            cancelledByUs.insert(id)
            tasks.removeValue(forKey: id)
            completionHandler(.cancel)
            if status == .probing { handleProbe(http) }
            return
        }
        guard let idx = active[id], let s = state else { return completionHandler(.cancel) }
        let ok = s.acceptsRanges ? http.statusCode == 206
                                 : (200..<300).contains(http.statusCode) && s.segments[idx].position == 0
        if !ok {
            lastError = "HTTP \(http.statusCode) khi tải đoạn \(idx)"
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        guard status == .downloading, let idx = active[id], state != nil, let file else { return }
        let seg = state!.segments[idx]
        let chunk = Int64(data.count) > seg.remaining ? data.prefix(Int(seg.remaining)) : data
        if !chunk.isEmpty {
            do {
                try file.seek(toOffset: UInt64(seg.position))
                try file.write(contentsOf: chunk)
            } catch {
                return fail("Lỗi ghi file: \(error.localizedDescription)")
            }
            state!.segments[idx].downloaded += Int64(chunk.count)
            retries[idx] = 0
            throttle(bytes: chunk.count)
        }
        if state!.segments[idx].isComplete {
            // Finished (or the segment was shortened by a split): reuse the slot.
            detach(taskID: id, cancel: true)
            fillConnections()
        }
        if Date().timeIntervalSince(lastSave) >= options.saveInterval { saveState() }
        notify()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        if cancelledByUs.remove(id) != nil { return }
        if id == probeTaskID {
            probeTaskID = nil
            tasks.removeValue(forKey: id)
            return fail(error?.localizedDescription ?? lastError ?? "Không kết nối được")
        }
        guard let idx = active.removeValue(forKey: id) else { return }
        tasks.removeValue(forKey: id)
        guard status == .downloading, state != nil else { return }

        if error == nil {
            if state!.segments[idx].isComplete { return fillConnections() }
            if state!.totalSize == nil {
                // Unknown length: the server closing the stream means we're done.
                let pos = state!.segments[idx].position
                state!.segments[idx].end = pos - 1
                state!.totalSize = pos
                return fillConnections()
            }
        }
        let attempt = (retries[idx] ?? 0) + 1
        retries[idx] = attempt
        let reason = error?.localizedDescription ?? lastError ?? "Kết nối bị đóng sớm"
        if attempt > options.maxRetries {
            return fail("Đoạn \(idx) lỗi sau \(options.maxRetries) lần thử: \(reason)")
        }
        saveState()
        let delay = min(pow(2.0, Double(attempt - 1)), 30)
        after(delay) { $0.fillConnections() }
    }

    // MARK: Speed limiter

    private func throttle(bytes: Int) {
        let limit = Double(options.speedLimit)
        guard limit > 0 else { return }
        let now = Date()
        tokens = min(limit, tokens + limit * now.timeIntervalSince(lastRefill)) - Double(bytes)
        lastRefill = now
        guard tokens < 0, !throttled else { return }
        throttled = true
        tasks.values.forEach { $0.suspend() }
        let wait = -tokens / limit
        after(wait) { e in
            e.throttled = false
            e.lastRefill = Date()
            e.tokens = 0
            if e.status == .downloading { e.tasks.values.forEach { $0.resume() } }
        }
    }

    // MARK: Helpers

    /// Runs `work` on the engine queue after `delay` seconds.
    private func after(_ delay: TimeInterval, _ work: @escaping @Sendable (DownloadEngine) -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.queue.addOperation { work(self) }
        }
    }

    private func detach(taskID id: Int, cancel: Bool) {
        active.removeValue(forKey: id)
        if let t = tasks.removeValue(forKey: id), cancel {
            cancelledByUs.insert(id)
            t.cancel()
        }
    }

    private func stopAll() {
        for (id, t) in tasks {
            cancelledByUs.insert(id)
            t.cancel()
        }
        tasks.removeAll()
        active.removeAll()
        probeTaskID = nil
    }

    private func fail(_ message: String) {
        stopAll()
        status = .failed(message)
        saveState()
        closeFile()
        notify(force: true)
    }

    private func makeRequest() -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = options.requestTimeout
        for (k, v) in options.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return req
    }

    private func header(_ r: HTTPURLResponse, _ name: String) -> String? {
        let key = name.lowercased()
        for (k, v) in r.allHeaderFields where (k as? String)?.lowercased() == key {
            return v as? String
        }
        return nil
    }

    private func loadState() -> DownloadState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(DownloadState.self, from: data)
    }

    private func saveState() {
        lastSave = Date()
        guard let state else { return }
        try? file?.synchronize()
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    private func closeFile() {
        try? file?.synchronize()
        try? file?.close()
        file = nil
    }

    private func uniqueDestination(for name: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(name)
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var n = 1
        while fm.fileExists(atPath: candidate.path) {
            let newName = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = directory.appendingPathComponent(newName)
            n += 1
        }
        return candidate
    }

    private func makeSnapshot() -> DownloadSnapshot {
        DownloadSnapshot(status: status, fileName: state?.fileName, totalSize: state?.totalSize,
                         downloaded: state?.segments.reduce(0) { $0 + $1.downloaded } ?? 0,
                         activeConnections: active.count, segments: state?.segments ?? [])
    }

    private func notify(force: Bool = false) {
        guard let onUpdate else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastNotify) >= 0.25 else { return }
        lastNotify = now
        onUpdate(makeSnapshot())
    }
}
