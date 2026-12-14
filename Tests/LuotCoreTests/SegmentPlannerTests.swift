import XCTest
@testable import LuotCore

final class SegmentPlannerTests: XCTestCase {
    let planner = SegmentPlanner(minSplitSize: 10)

    func testFirstAssignmentTakesWholeFile() {
        var segs = [Segment(start: 0, end: 999)]
        XCTAssertEqual(planner.nextAssignment(segments: &segs, busy: []), 0)
        XCTAssertEqual(segs.count, 1)
    }

    func testSplitsLargestBusySegmentInHalf() {
        var segs = [Segment(start: 0, end: 999, downloaded: 100)]
        let idx = planner.nextAssignment(segments: &segs, busy: [0])
        XCTAssertEqual(idx, 1)
        XCTAssertEqual(segs[0], Segment(start: 0, end: 549, downloaded: 100))
        XCTAssertEqual(segs[1], Segment(start: 550, end: 999))
        // Every byte is covered exactly once.
        XCTAssertEqual(segs[0].remaining + segs[1].remaining + segs[0].downloaded, 1000)
    }

    func testPrefersIdleSegmentOverSplitting() {
        var segs = [Segment(start: 0, end: 499), Segment(start: 500, end: 999, downloaded: 20)]
        XCTAssertEqual(planner.nextAssignment(segments: &segs, busy: [0]), 1)
        XCTAssertEqual(segs.count, 2)
    }

    func testDoesNotSplitTinySegments() {
        var segs = [Segment(start: 0, end: 18)]
        XCTAssertNil(planner.nextAssignment(segments: &segs, busy: [0]))
    }

    func testRepeatedSplitsCoverFileWithoutGaps() {
        var segs = [Segment(start: 0, end: 9_999)]
        var busy: Set<Int> = []
        while let i = planner.nextAssignment(segments: &segs, busy: busy), busy.count < 8 { busy.insert(i) }
        let sorted = segs.sorted { $0.start < $1.start }
        XCTAssertEqual(sorted.first?.start, 0)
        XCTAssertEqual(sorted.last?.end, 9_999)
        for (a, b) in zip(sorted, sorted.dropFirst()) { XCTAssertEqual(a.end + 1, b.start) }
    }

    func testContentHelpers() {
        XCTAssertEqual(HTTPHelpers.totalSize(fromContentRange: "bytes 0-0/12345"), 12345)
        XCTAssertNil(HTTPHelpers.totalSize(fromContentRange: "bytes 0-0/*"))
        XCTAssertEqual(HTTPHelpers.fileName(fromContentDisposition: "attachment; filename=\"a b.zip\""), "a b.zip")
        XCTAssertEqual(HTTPHelpers.fileName(fromContentDisposition: "attachment; filename=x; filename*=UTF-8''T%C3%A0i%20li%E1%BB%87u.pdf"), "Tài liệu.pdf")
        XCTAssertEqual(HTTPHelpers.fileName(fromContentDisposition: "attachment; filename=\"../../etc/passwd\""), ".._.._etc_passwd")
    }
}
