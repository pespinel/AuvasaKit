import Foundation
import XCTest
@testable import AuvasaKit

/// The date helpers kept for compatibility now follow the Madrid calendar
final class TimeUtilsMadridTests: XCTestCase {
    func testDateHelpersUseMadridTime() throws {
        // 23:30 UTC on 1 December is 00:30 on 2 December in Madrid
        let date = Date(timeIntervalSince1970: 1_796_167_800)
        XCTAssertEqual(TimeUtils.currentGTFSTime(date), "00:30:00")
        XCTAssertEqual(TimeUtils.formatGTFSDate(date), "20261202")
        XCTAssertEqual(TimeUtils.dayOfWeek(date), 3)
        let parsed = try XCTUnwrap(TimeUtils.parseGTFSDate("20261202"))
        XCTAssertEqual(TimeUtils.formatGTFSDate(parsed), "20261202")
    }
}
