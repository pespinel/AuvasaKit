import Foundation
import XCTest
@testable import AuvasaKit

/// Arrivals at a stop from the static timetable and the real-time feed together, as an app gets them
final class StopArrivalsTests: XCTestCase {
    /// Wednesday 2 December 2026, 10:00 in Valladolid
    private let now = madrid(2_026, 12, 2, 10, 0)
    private var serviceDay: Date {
        TransitClock.serviceDay(containing: now)
    }
    private var serviceDate: String {
        TransitClock.serviceDateString(serviceDay)
    }

    private static func madrid(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        return TransitClock.calendar.date(from: components) ?? .distantPast
    }

    private func time(_ gtfsTime: String) -> Date {
        TransitClock.date(gtfsTime: gtfsTime, serviceDay: serviceDay) ?? .distantPast
    }

    /// The service an arrival belongs to: a duplicate trip ID counts as the trip it repeats
    private static func service(_ arrival: Arrival) -> String {
        arrival.trip.id == "NEXT_DUP" ? "NEXT" : arrival.trip.id
    }

    override func setUp() {
        StubURLProtocol.reset()
    }

    /// Every case the stop "S" can show at 10:00
    private let fixture = GTFSFixture(trips: [
        // Due at 09:55 but 10 minutes late: still to come
        .init(id: "LATE", route: "R1", stops: [("A", "09:50:00"), ("S", "09:55:00"), ("B", "10:00:00")]),
        // No real-time: the timetable
        .init(id: "NEXT", route: "R1", stops: [("A", "10:05:00"), ("S", "10:10:00"), ("B", "10:15:00")]),
        // The same service published again under another trip ID
        .init(id: "NEXT_DUP", route: "R1", stops: [("A", "10:05:00"), ("S", "10:10:00"), ("B", "10:15:00")]),
        // A trip of a route missing from routes.txt: nothing to show it with
        .init(id: "NO_ROUTE", route: "R9", stops: [("A", "10:06:00"), ("S", "10:11:00")]),
        // A service that doesn't run today
        .init(id: "HOLIDAY", route: "R1", service: "NEVER", stops: [("A", "10:07:00"), ("S", "10:12:00")]),
        .init(id: "CANCELED", route: "R1", stops: [("A", "10:15:00"), ("S", "10:20:00")]),
        .init(id: "SKIPS", route: "R1", stops: [("A", "10:25:00"), ("S", "10:30:00")]),
        // Already past S: the feed only has its later stops
        .init(id: "GONE", route: "R1", stops: [("A", "09:40:00"), ("S", "09:45:00"), ("B", "09:58:00")]),
        // Real-time only at A: the delay carries forward to S
        .init(
            id: "PROPAGATED",
            route: "R2",
            headsign: "Norte",
            stops: [("A", "10:35:00"), ("S", "10:40:00"), ("B", "10:45:00")]
        ),
        // A loop visiting S twice; the feed has the second visit
        .init(
            id: "LOOP",
            route: "R2",
            headsign: "Circular",
            stops: [("A", "10:50:00"), ("S", "10:55:00"), ("B", "11:00:00"), ("S", "11:05:00")]
        ),
        // The feed names this run with another trip ID: matched by route and start time
        .init(id: "RENAMED", route: "R2", headsign: "Sur", direction: 1, stops: [("A", "11:15:00"), ("S", "11:20:00")])
    ])

    private func feed() throws -> Data {
        try RealtimeFeed.tripUpdates([
            .init(tripId: "LATE", startDate: serviceDate, stops: [.init(sequence: 2, delay: 600)]),
            .init(tripId: "CANCELED", canceled: true),
            .init(tripId: "SKIPS", stops: [.init(sequence: 2, skipped: true)]),
            .init(tripId: "GONE", stops: [.init(sequence: 3, delay: 0)]),
            .init(tripId: "PROPAGATED", stops: [.init(sequence: 1, delay: 180)]),
            .init(tripId: "LOOP", stops: [.init(sequence: 4, time: time("11:09:00"))]),
            .init(
                tripId: "AUVASA_RT_42",
                routeId: "R2",
                startTime: "11:15:00",
                startDate: serviceDate,
                stops: [.init(stopId: "S", delay: 60)]
            ),
            // Yesterday's run of a trip: must not move today's
            .init(tripId: "NEXT", startDate: "20261201", stops: [.init(sequence: 2, delay: 900)])
        ])
    }

    func testArrivalsCombineTimetableAndRealtime() async throws {
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: feed())
        let client = try await FeedHarness.client(gtfs: fixture)

        let result = try await client.buildStopArrivals(stopId: "S", limit: 10, now: now)

        XCTAssertTrue(result.realtime.isAvailable)
        let listed = result.arrivals
            .map { "\(Self.service($0))@\(TransitClock.gtfsTime(of: $0.bestTime, serviceDay: serviceDay))" }
        XCTAssertEqual(listed, [
            "LATE@10:05:00",
            "NEXT@10:10:00",
            "PROPAGATED@10:43:00",
            "LOOP@11:09:00",
            "RENAMED@11:21:00"
        ])

        let late = try XCTUnwrap(result.arrivals.first)
        XCTAssertTrue(late.realtimeAvailable)
        XCTAssertEqual(late.delay, 600)
        XCTAssertEqual(late.scheduledTime, time("09:55:00"))

        let next = try XCTUnwrap(result.arrivals.first { Self.service($0) == "NEXT" })
        XCTAssertFalse(next.realtimeAvailable, "yesterday's update must not apply")

        let loop = try XCTUnwrap(result.arrivals.first { $0.trip.id == "LOOP" })
        XCTAssertEqual(loop.stopSequence, 4)
    }

    func testLimitKeepsTheSoonest() async throws {
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: feed())
        let client = try await FeedHarness.client(gtfs: fixture)

        let result = try await client.buildStopArrivals(stopId: "S", limit: 2, now: now)

        XCTAssertEqual(result.arrivals.map(Self.service), ["LATE", "NEXT"])
    }

    func testFailingFeedGivesTheTimetable() async throws {
        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 500)
        let client = try await FeedHarness.client(gtfs: fixture)

        let result = try await client.buildStopArrivals(stopId: "S", limit: 10, now: now)

        XCTAssertEqual(result.realtime, .unavailable)
        XCTAssertFalse(result.realtime.isAvailable)
        // Without real-time, buses already due are not looked at
        XCTAssertEqual(
            result.arrivals.map(Self.service),
            ["NEXT", "CANCELED", "SKIPS", "PROPAGATED", "LOOP", "LOOP", "RENAMED"]
        )
        XCTAssertTrue(result.arrivals.allSatisfy { !$0.realtimeAvailable })
    }

    func testStaleFeedGivesTheTimetable() async throws {
        let old = Date().addingTimeInterval(-RealtimeService.maxFeedAge - 60)
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: RealtimeFeed.tripUpdates([], generatedAt: old))
        let client = try await FeedHarness.client(gtfs: fixture)

        let result = try await client.buildStopArrivals(stopId: "S", limit: 3, now: now)

        XCTAssertEqual(result.realtime, .unavailable)
        XCTAssertEqual(result.arrivals.map(Self.service), ["NEXT", "CANCELED", "SKIPS"])
    }

    func testTripsAfterMidnightBelongToYesterday() async throws {
        let night = GTFSFixture(trips: [
            .init(id: "OWL", route: "R1", stops: [("A", "24:05:00"), ("S", "24:10:00")]),
            .init(id: "FIRST", route: "R1", stops: [("A", "06:00:00"), ("S", "06:05:00")])
        ])
        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 503)
        let client = try await FeedHarness.client(gtfs: night)
        let afterMidnight = Self.madrid(2_026, 12, 3, 0, 5)

        let result = try await client.buildStopArrivals(stopId: "S", limit: 2, now: afterMidnight)

        XCTAssertEqual(result.arrivals.map(\.trip.id), ["OWL", "FIRST"])
        XCTAssertEqual(result.arrivals.first?.scheduledTime, Self.madrid(2_026, 12, 3, 0, 10))
    }

    func testPublicArrivalsUseTheCurrentTime() async throws {
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: RealtimeFeed.tripUpdates([]))
        let client = try await FeedHarness.client(gtfs: fixture)

        let result = try await client.getArrivals(stopId: "S", limit: 5)

        XCTAssertTrue(result.realtime.isAvailable)
        XCTAssertLessThanOrEqual(result.arrivals.count, 5)
    }

    func testConcurrentReadsShareOneDownload() async throws {
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: feed())
        let client = try await FeedHarness.client(gtfs: fixture)

        async let first = client.buildStopArrivals(stopId: "S", limit: 5, now: now)
        async let second = client.buildStopArrivals(stopId: "A", limit: 5, now: now)
        _ = try await (first, second)
        _ = try await client.buildStopArrivals(stopId: "B", limit: 5, now: now)

        XCTAssertEqual(StubURLProtocol.requests(to: FeedHarness.tripUpdatesPath), 1)
    }
}
