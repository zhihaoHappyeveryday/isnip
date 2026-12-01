import XCTest
@testable import AirSnipCore

final class LongshotSnapshotTests: XCTestCase {
    func testRepeatedRowsReuseVerifiedComparisonsWithoutChangingScoredMatch() {
        func signatures(_ offset: Int) -> RowSignatures {
            let rows = (0..<96).flatMap { y -> [UInt8] in
                let value = UInt8(((y+offset)/4 % 7) * 37)
                return Array(repeating: [value,255-value,value,255], count: 32).flatMap { $0 }
            }
            return RowSignatures(rgba: rows, width: 32, height: 96)
        }
        let before = signatures(0), after = signatures(7)
        let counts = LongshotStitcher.ComparisonCounts()
        func match(_ indexed: Bool) -> LongshotMatch {
            LongshotStitcher.locateWithSignaturesScored(prev: before, next: after, fixedTop: 0, fixedBottom: 0,
                activeBins: [], params: .init(), reuseComparisons: indexed, counts: counts).match
        }
        let reference = match(false), baseline = counts.full
        counts.full = 0
        XCTAssertEqual(match(true), reference)
        XCTAssertGreaterThan(counts.indexed, 0)
        XCTAssertLessThan(counts.full, baseline)
    }

    func testFrozenPagesStayReadableAcrossRefreshAppendTrimAndReuse() {
        var rows = StitchedRows(width: 3)
        func bytes(_ n: Int, _ fill: UInt8) -> [UInt8] { Array(repeating: fill, count: n * 12) }
        rows.write(bytes(32, 10), startingAt: 0)
        let snapshot = rows
        XCTAssertEqual(rows.pagesCopied, 0)
        rows.write(bytes(1, 20), startingAt: 2)
        rows.write(bytes(3, 30), startingAt: 31)
        rows.trim(first: 0, end: 12)
        rows.write(bytes(8, 40), startingAt: 12)
        XCTAssertEqual(rows.pagesCopied, 2)
        XCTAssertEqual(snapshot.first, 0)
        XCTAssertEqual(snapshot.end, 32)
        XCTAssertTrue((0..<32).allSatisfy { snapshot.row($0).allSatisfy { $0 == 10 } })
        XCTAssertEqual(Array(rows.row(2)), bytes(1,20))
        XCTAssertEqual(Array(rows.row(16)), bytes(1,40))
    }
}
