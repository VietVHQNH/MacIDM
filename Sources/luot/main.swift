import Foundation
import LuotCore

// Usage: luot <url> [-o dir] [-n connections] [-l bytesPerSecond] [-H "Name: value"]...
// Ctrl+C pauses and saves progress; run the same command again to resume.

final class WarningBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    func set(_ s: String) { lock.lock(); text = s; lock.unlock() }
    var value: String? { lock.lock(); defer { lock.unlock() }; return text }
}

var args = Array(CommandLine.arguments.dropFirst())

if args.first == "serve" {
    // Runs jobs queued by the browser extension. Stop with Ctrl+C.
    args.removeFirst()
    var dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    var jobsRoot = JobQueue.defaultRoot
    var once = false
    while !args.isEmpty {
        switch args.removeFirst() {
        case "-o": dir = URL(fileURLWithPath: args.removeFirst())
        case "--jobs": jobsRoot = URL(fileURLWithPath: args.removeFirst())
        case "--once": once = true   // exit when the queue is empty (for tests)
        default: break
        }
    }
    let queue = JobQueue(root: jobsRoot)
    Task {
        print("Đang chờ việc từ trình duyệt, lưu vào \(dir.path)")
        while true {
            guard let job = queue.nextJob() else {
                if once { exit(0) }
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            try? queue.setStatus(JobStatus(id: job.id, state: .running, progress: 0))
            print("Tải: \(job.url.absoluteString)")
            do {
                let warning = WarningBox()
                let out = try await JobRunner.run(job, into: dir, onWarning: { warning.set($0) }) { p in
                    try? queue.setStatus(JobStatus(id: job.id, state: .running, progress: p))
                }
                try? queue.setStatus(JobStatus(id: job.id, state: .done, message: warning.value, progress: 1, outputPath: out.path))
                if let w = warning.value { print("Cảnh báo: \(w)") }
                print("Xong: \(out.path)")
            } catch {
                try? queue.setStatus(JobStatus(id: job.id, state: .failed, message: "\(error)"))
                print("Lỗi: \(error)")
            }
            queue.finish(job)
        }
    }
    dispatchMain()
}

var options = DownloadOptions()
var outDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
var urlString: String?
var variantIndex = 0
var listVariants = false
var skipMissing = false

while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "-o": outDir = URL(fileURLWithPath: args.removeFirst())
    case "-n": options.maxConnections = Int(args.removeFirst()) ?? 8
    case "-v": variantIndex = Int(args.removeFirst()) ?? 0
    case "--list": listVariants = true
    case "--skip-missing": skipMissing = true
    case "-l": options.speedLimit = Int64(args.removeFirst()) ?? 0
    case "-H":
        let h = args.removeFirst()
        if let c = h.firstIndex(of: ":") {
            options.headers[String(h[..<c])] = h[h.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
    default: urlString = a
    }
}

guard let urlString, let url = URL(string: urlString) else {
    FileHandle.standardError.write("Cách dùng: luot <url> [-o thư mục] [-n số kết nối] [-l byte/giây] [-H \"Tên: giá trị\"]\n".data(using: .utf8)!)
    exit(2)
}

@Sendable func human(_ b: Int64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var v = Double(b), i = 0
    while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: "%.1f %@", v, units[i])
}

if url.path.lowercased().hasSuffix(".m3u8") {
    // HLS: pick a variant (0 = best quality), download segments in parallel and join them.
    let hls = HLSDownloader(playlistURL: url, directory: outDir, headers: options.headers,
                            concurrency: options.maxConnections)
    hls.skipMissing = skipMissing
    Task {
        do {
            if listVariants, case .master(let vs) = try await hls.fetchPlaylist() {
                for (i, v) in vs.enumerated() { print("\(i): \(v.label)") }
                exit(0)
            }
            let (media, variant) = try await hls.mediaPlaylist(variant: variantIndex)
            if let v = variant { print("Chất lượng: \(v.label)") }
            print("\(media.segments.count) mảnh, \(Int(media.totalDuration)) giây")
            let name = url.deletingPathExtension().lastPathComponent
            let start = Date()
            let dest = try await hls.download(media, fileName: name) { p in
                let pct = Double(p.completedSegments) * 100 / Double(max(1, p.totalSegments))
                print(String(format: "\r%5.1f%%  %d/%d mảnh  %@   ", pct, p.completedSegments, p.totalSegments, human(p.downloadedBytes)),
                      terminator: "")
                fflush(stdout)
            }
            if !hls.missingSegments.isEmpty {
                print("\nCảnh báo: thiếu \(hls.missingSegments.count)/\(media.segments.count) mảnh (server trả 404), video có đoạn bị nhảy.")
            }
            print("\nXong: \(dest.path) trong \(String(format: "%.1f", Date().timeIntervalSince(start))) giây")
            exit(0)
        } catch {
            print("\nLỗi: \(error)")
            exit(1)
        }
    }
    dispatchMain()
}

let engine = DownloadEngine(url: url, directory: outDir, options: options)
let started = Date()
var lastBytes: Int64 = 0
var lastTime = Date()
var speed = 0.0

engine.onUpdate = { snap in
    switch snap.status {
    case .downloading:
        let now = Date()
        let dt = now.timeIntervalSince(lastTime)
        if dt > 0.5 {
            speed = Double(snap.downloaded - lastBytes) / dt
            lastBytes = snap.downloaded
            lastTime = now
        }
        let total = snap.totalSize.map(human) ?? "?"
        let pct = snap.totalSize.map { $0 > 0 ? Double(snap.downloaded) * 100 / Double($0) : 100 } ?? 0
        print(String(format: "\r%5.1f%%  %@ / %@  %@/s  %d kết nối, %d đoạn   ", pct, human(snap.downloaded), total,
                     human(Int64(speed)), snap.activeConnections, snap.segments.count), terminator: "")
        fflush(stdout)
    case .completed(let dest):
        let secs = Date().timeIntervalSince(started)
        print("\nXong: \(dest.path) (\(human(snap.downloaded)) trong \(String(format: "%.1f", secs)) giây)")
        exit(0)
    case .failed(let msg):
        print("\nLỗi: \(msg)")
        exit(1)
    case .paused:
        print("\nĐã tạm dừng, chạy lại lệnh để tải tiếp.")
    default: break
    }
}

signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler { engine.pause { exit(130) } }
sigint.resume()

engine.start()
dispatchMain()
