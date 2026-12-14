import Foundation

/// A contiguous byte range of the target file. `end` is inclusive.
public struct Segment: Codable, Equatable, Sendable {
    public var start: Int64
    public var end: Int64
    public var downloaded: Int64

    public init(start: Int64, end: Int64, downloaded: Int64 = 0) {
        self.start = start
        self.end = end
        self.downloaded = downloaded
    }

    /// Next byte offset to fetch.
    public var position: Int64 { start + downloaded }
    public var remaining: Int64 { max(0, end - position + 1) }
    public var isComplete: Bool { remaining == 0 }
}

/// Dynamic segmentation: a file starts as one segment. Whenever a connection
/// is free it takes an idle unfinished segment, or else halves the largest
/// segment still being downloaded and takes the second half.
public struct SegmentPlanner: Sendable {
    /// A segment is only split when each half would be at least this big.
    public var minSplitSize: Int64

    public init(minSplitSize: Int64 = 512 * 1024) {
        self.minSplitSize = minSplitSize
    }

    /// Picks the segment a free connection should download, splitting one
    /// if needed. `busy` holds indices of segments that already have a
    /// connection. Returns nil when there is nothing worth taking.
    public func nextAssignment(segments: inout [Segment], busy: Set<Int>) -> Int? {
        let idle = segments.indices.filter { !busy.contains($0) && !segments[$0].isComplete }
        if let i = idle.max(by: { segments[$0].remaining < segments[$1].remaining }) {
            return i
        }
        let candidates = segments.indices.filter { busy.contains($0) }
        guard let i = candidates.max(by: { segments[$0].remaining < segments[$1].remaining }) else {
            return nil
        }
        let seg = segments[i]
        guard seg.remaining >= minSplitSize * 2 else { return nil }
        let newStart = seg.position + seg.remaining / 2
        segments[i].end = newStart - 1
        segments.append(Segment(start: newStart, end: seg.end))
        return segments.count - 1
    }
}
