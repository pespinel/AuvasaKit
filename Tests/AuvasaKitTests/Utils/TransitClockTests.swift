import Foundation
import XCTest
@testable import AuvasaKit

final class TransitClockTests: XCTestCase {
    private func madrid(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        var components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        components.timeZone = TimeZone(identifier: "Europe/Madrid")
        return TransitClock.calendar.date(from: components) ?? Date.distantPast
    }

    func testGTFSTimeIsMadridTimeOnTheServiceDay() {
        let serviceDay = madrid(2_026, 12, 1)
        XCTAssertEqual(TransitClock.date(gtfsTime: "08:15:00", serviceDay: serviceDay), madrid(2_026, 12, 1, 8, 15))
    }

    func testTimesPastMidnightBelongToTheNextCalendarDay() {
        let serviceDay = madrid(2_026, 12, 1)
        XCTAssertEqual(TransitClock.date(gtfsTime: "25:30:00", serviceDay: serviceDay), madrid(2_026, 12, 2, 1, 30))
        XCTAssertEqual(TransitClock.gtfsTime(of: madrid(2_026, 12, 2, 0, 30), serviceDay: serviceDay), "24:30:00")
    }

    func testYesterdaysServiceIsActiveOnlyWhileItsLateTripsRun() {
        XCTAssertEqual(
            TransitClock.activeServiceDays(at: madrid(2_026, 12, 2, 0, 30)),
            [madrid(2_026, 12, 2), madrid(2_026, 12, 1)]
        )
        XCTAssertEqual(TransitClock.activeServiceDays(at: madrid(2_026, 12, 2, 12, 0)), [madrid(2_026, 12, 2)])
    }

    func testDaylightSavingDayMeasuresFromNoonMinusTwelveHours() {
        // 29 March 2026: clocks go forward at 02:00. GTFS times count from noon minus 12 h, so noon
        // stays noon and 03:00 is the first hour after the jump.
        let serviceDay = madrid(2_026, 3, 29)
        XCTAssertEqual(TransitClock.date(gtfsTime: "12:00:00", serviceDay: serviceDay), madrid(2_026, 3, 29, 12, 0))
        XCTAssertEqual(TransitClock.date(gtfsTime: "03:00:00", serviceDay: serviceDay), madrid(2_026, 3, 29, 3, 0))
    }

    func testServiceDateStringsAreGregorian() {
        XCTAssertEqual(TransitClock.serviceDateString(madrid(2_026, 12, 1)), "20261201")
        XCTAssertEqual(TransitClock.serviceDay(fromDateString: "20261201"), madrid(2_026, 12, 1))
        XCTAssertNil(TransitClock.serviceDay(fromDateString: "2026-12-01"))
    }

    func testServiceDayIsMadridsEvenAroundUTCMidnight() {
        // 23:30 UTC on 1 December is already 2 December in Madrid
        let lateUTC = Date(timeIntervalSince1970: 1_796_167_800) // 2026-12-01 23:30 UTC
        XCTAssertEqual(TransitClock.serviceDateString(TransitClock.serviceDay(containing: lateUTC)), "20261202")
    }
}
