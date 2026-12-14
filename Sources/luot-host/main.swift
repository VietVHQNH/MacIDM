import Foundation
import LuotCore

// Chrome native messaging host. Protocol: each message is a 4-byte little-endian length
// followed by UTF-8 JSON, on stdin/stdout. The extension sends requests; this process
// validates them and writes them to the job queue for the app (or `luot serve`) to run.
//
//   {"action":"ping"}
//   {"action":"download","url":"...","kind":"file|hls","fileName":"...","pageURL":"...","headers":{...}}
//   {"action":"status","id":"..."}

let queue = JobQueue()
let stdin = FileHandle.standardInput
let stdout = FileHandle.standardOutput

func readMessage() -> [String: Any]? {
    guard let lenData = try? stdin.read(upToCount: 4), lenData.count == 4 else { return nil }
    let len = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
    guard len > 0, len < 4 * 1024 * 1024, let body = try? stdin.read(upToCount: Int(len)), body.count == Int(len) else { return nil }
    return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
}

func send(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    var len = UInt32(data.count).littleEndian
    stdout.write(Data(bytes: &len, count: 4))
    stdout.write(data)
}

func handle(_ m: [String: Any]) -> [String: Any] {
    switch m["action"] as? String {
    case "ping":
        return ["ok": true, "version": "0.1"]
    case "download":
        guard let u = m["url"] as? String, let url = URL(string: u),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return ["ok": false, "error": "URL không hợp lệ"]
        }
        let kind = (m["kind"] as? String).flatMap(DownloadJob.Kind.init(rawValue:))
        var name = m["fileName"] as? String
        if let n = name { name = n.isEmpty ? nil : n }
        let job = DownloadJob(url: url, kind: kind, fileName: name,
                              headers: (m["headers"] as? [String: String]) ?? [:],
                              pageURL: (m["pageURL"] as? String).flatMap(URL.init(string:)),
                              skipMissing: m["skipMissing"] as? Bool)
        do {
            try queue.enqueue(job)
            return ["ok": true, "id": job.id]
        } catch {
            return ["ok": false, "error": "\(error)"]
        }
    case "status":
        guard let id = m["id"] as? String, let s = queue.readStatus(id: id) else {
            return ["ok": false, "error": "không tìm thấy"]
        }
        return ["ok": true, "state": s.state.rawValue, "progress": s.progress ?? 0,
                "message": s.message ?? "", "output": s.outputPath ?? ""]
    default:
        return ["ok": false, "error": "action không được hỗ trợ"]
    }
}

while let msg = readMessage() {
    send(handle(msg))
}
