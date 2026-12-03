import Foundation
import XCTest
@testable import AuvasaKit

/// Timetable queries against a loaded GTFS feed: active services and upcoming departures
final class ScheduleQueriesTests: XCTestCase {
    override func setUp() {
        StubURLProtocol.reset()
    }

    private static func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        TransitClock.calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? .distantPast
    }

    func testCalendarDatesAddAndRemoveServices() async throws {
        let fixture = GTFSFixture(
            trips: [.init(id: "T", route: "R1", stops: [("A", "10:00:00")])],
            calendarDates: ["EXTRA,20261208,1", "WEEK,20261208,2", "BROKEN,20261208,7"]
        )
        let client = try await FeedHarness.client(gtfs: fixture)
        let holiday = Self.day(2_026, 12, 8)
        let normal = Self.day(2_026, 12, 9)

        let onHoliday = try await client.scheduleService.activeServiceIds(onServiceDay: holiday)
        XCTAssertEqual(onHoliday, ["EXTRA"])
        let onNormalDay = try await client.scheduleService.activeServiceIds(onServiceDay: normal)
        XCTAssertEqual(onNormalDay, ["WEEK"])

        let weekRunsOnHoliday = try await client.isServiceActive(serviceId: "WEEK", on: holiday)
        XCTAssertFalse(weekRunsOnHoliday)
        let extraRunsOnHoliday = try await client.isServiceActive(serviceId: "EXTRA", on: holiday)
        XCTAssertTrue(extraRunsOnHoliday)
    }

    func testActiveServicesAreCachedPerDay() async throws {
        let client = try await FeedHarness.client(gtfs: GTFSFixture(trips: []))
        for offset in 0..<10 {
            let day = Self.day(2_026, 12, 1 + offset)
            let services = try await client.scheduleService.activeServiceIds(onServiceDay: day)
            XCTAssertEqual(services, ["WEEK"])
        }
        let again = try await client.scheduleService.activeServiceIds(onServiceDay: Self.day(2_026, 12, 10))
        XCTAssertEqual(again, ["WEEK"])
    }

    func testScheduledDeparturesAndNextArrivalsFromNow() async throws {
        let serviceDay = TransitClock.serviceDay(containing: Date())
        func gtfs(_ minutes: Double) -> String {
            TransitClock.gtfsTime(of: Date().addingTimeInterval(minutes * 60), serviceDay: serviceDay)
        }
        let fixture = GTFSFixture(trips: [
            .init(id: "PAST", route: "R1", stops: [("S", gtfs(-30))]),
            .init(id: "SOON", route: "R1", stops: [("S", gtfs(10))]),
            .init(id: "LATER", route: "R2", stops: [("S", gtfs(40))]),
            .init(id: "OFF", route: "R2", service: "NEVER", stops: [("S", gtfs(20))])
        ])
        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 500)
        let client = try await FeedHarness.client(gtfs: fixture)

        let departures = try await client.getScheduledDepartures(stopId: "S", limit: 5)
        XCTAssertEqual(departures.map(\.tripId).filter { $0 != "PAST" }, ["SOON", "LATER"])
        XCTAssertFalse(departures.contains { $0.tripId == "OFF" })

        let arrivals = try await client.getNextArrivals(stopId: "S", limit: 1)
        XCTAssertEqual(arrivals.map(\.trip.id), ["SOON"])
    }

    func testTripIdsForManyServiceSetsStayCorrect() async throws {
        // A different extra service each day of a week: every day has its own set of services
        let days = (1...7).map { Self.day(2_026, 12, $0) }
        let fixture = GTFSFixture(
            trips: [.init(id: "T1", route: "R1", stops: [("S", "10:00:00")])]
                + (1...7)
                .map { .init(id: "X\($0)", route: "R2", service: "EXTRA\($0)", stops: [("S", "10:0\($0):00")]) },
            calendarDates: (1...7).map { "EXTRA\($0),2026120\($0),1" }
        )
        let client = try await FeedHarness.client(gtfs: fixture)

        // Past the cache's few entries, earlier sets are evicted and must still come out right
        for (index, day) in Array(days.enumerated()) + Array(days.enumerated()) {
            let departures = try await client.scheduleService.fetchDepartures(
                stopId: "S",
                serviceDay: day,
                fromTime: "09:00:00",
                limit: 10
            )
            XCTAssertEqual(departures.map(\.tripId), ["T1", "X\(index + 1)"])
        }
    }
}
