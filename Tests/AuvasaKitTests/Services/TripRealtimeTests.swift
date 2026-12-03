import Foundation
import XCTest
@testable import AuvasaKit

/// Trip details, vehicles and stop predictions read through a client, with stubbed feeds
final class TripRealtimeTests: XCTestCase {
    override func setUp() {
        StubURLProtocol.reset()
    }

    /// Today's service day and GTFS times around the current time, so the public APIs (which read the
    /// clock) see the trip running
    private let serviceDay = TransitClock.serviceDay(containing: Date())
    private func gtfs(minutesFromNow minutes: Double) -> String {
        TransitClock.gtfsTime(of: Date().addingTimeInterval(minutes * 60), serviceDay: serviceDay)
    }

    private func runningTrip() -> GTFSFixture {
        GTFSFixture(trips: [
            .init(id: "RUN", route: "R1", stops: [
                ("A", gtfs(minutesFromNow: -10)),
                ("S", gtfs(minutesFromNow: -2)),
                ("B", gtfs(minutesFromNow: 5)),
                ("C", gtfs(minutesFromNow: 12))
            ]),
            .init(id: "OTHER", route: "R2", stops: [("A", gtfs(minutesFromNow: 30)), ("S", gtfs(minutesFromNow: 35))])
        ])
    }

    func testTripDetailsCombineScheduleVehicleAndDelay() async throws {
        let fixture = runningTrip()
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: RealtimeFeed.tripUpdates([
            .init(tripId: "RUN", delay: 120, stops: [.init(sequence: 3, delay: 120)])
        ]))
        try StubURLProtocol.set(FeedHarness.vehiclesPath, body: RealtimeFeed.vehicles([
            .init(id: "BUS7", tripId: "RUN", routeId: "R1", currentStopSequence: 3),
            .init(id: "BUS9", tripId: "OTHER", routeId: "R2")
        ]))
        let client = try await FeedHarness.client(gtfs: fixture)

        let details = try await client.getTripDetails(tripId: "RUN")

        XCTAssertEqual(details.route.id, "R1")
        XCTAssertTrue(details.realtimeAvailable)
        XCTAssertEqual(details.delay, 120)
        XCTAssertEqual(details.vehiclePosition?.vehicle.id, "BUS7")
        XCTAssertEqual(details.progress, 3.0 / 4.0)
        XCTAssertEqual(details.stopArrivals.map(\.stopId), ["A", "S", "B", "C"])
        // Stop B has its own update; C gets the delay carried forward
        XCTAssertEqual(details.stopArrivals[2].delay, 120)
        XCTAssertEqual(details.stopArrivals[3].delay, 120)
        XCTAssertNil(details.stopArrivals[0].delay, "stops before the first update stay on schedule")
    }

    func testTripDetailsWithoutRealtime() async throws {
        let fixture = runningTrip()
        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 404)
        StubURLProtocol.set(FeedHarness.vehiclesPath, status: 404)
        let client = try await FeedHarness.client(gtfs: fixture)

        let details = try await client.getTripDetails(tripId: "RUN")

        XCTAssertFalse(details.realtimeAvailable)
        XCTAssertNil(details.vehiclePosition)
        XCTAssertNil(details.progress)
        XCTAssertEqual(details.stopArrivals.count, 4)
        XCTAssertTrue(details.stopArrivals.allSatisfy { !$0.realtimeAvailable })
    }

    func testTripNotRunningTodayStillHasItsTimetable() async throws {
        var fixture = runningTrip()
        fixture.trips.append(.init(
            id: "SUNDAYS",
            route: "R2",
            service: "NEVER",
            stops: [("A", "08:00:00"), ("B", "08:10:00")]
        ))
        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 404)
        StubURLProtocol.set(FeedHarness.vehiclesPath, status: 404)
        let client = try await FeedHarness.client(gtfs: fixture)

        let details = try await client.getTripDetails(tripId: "SUNDAYS")

        let today = TransitClock.serviceDay(containing: Date())
        XCTAssertEqual(
            details.stopArrivals.first?.scheduledTime,
            TransitClock.date(gtfsTime: "08:00:00", serviceDay: today)
        )
        XCTAssertFalse(details.realtimeAvailable)
    }

    func testStaticDataUpdateDownloadsAndImportsTheFeed() async throws {
        let fixture = runningTrip()
        try StubURLProtocol.set("/gtfs", body: fixture.zip())
        URLProtocol.registerClass(StubURLProtocol.self)
        defer { URLProtocol.unregisterClass(StubURLProtocol.self) }
        let client = try await FeedHarness.client(gtfs: GTFSFixture(trips: []))

        try await client.updateStaticData()

        let trip = try await client.getTrip(id: "RUN")
        XCTAssertEqual(trip?.routeId, "R1")
    }

    func testConcurrentVehicleReadsShareOneDownload() async throws {
        try StubURLProtocol.set(
            FeedHarness.vehiclesPath,
            body: RealtimeFeed.vehicles([.init(id: "LIVE", tripId: "RUN", routeId: "R1")]),
            delay: 0.2
        )
        let client = try await FeedHarness.client(gtfs: runningTrip())

        async let first = client.fetchVehiclePositions()
        async let second = client.fetchVehiclePositions(routeId: "R1")
        let (all, onR1) = try await (first, second)

        XCTAssertEqual(all.map(\.vehicle.id), ["LIVE"])
        XCTAssertEqual(onR1.map(\.vehicle.id), ["LIVE"])
        XCTAssertEqual(StubURLProtocol.requests(to: FeedHarness.vehiclesPath), 1)
    }

    func testCancellingARequestIsNotANetworkError() async throws {
        StubURLProtocol.set(FeedHarness.alertsPath, body: Data(), delay: 2)
        let client = try await FeedHarness.client(gtfs: runningTrip())

        // Cancelled while the request is in flight
        let inFlight = Task { try await client.fetchAlerts() }
        try await Task.sleep(nanoseconds: 200_000_000)
        inFlight.cancel()
        await XCTAssertThrowsCancellation(try await inFlight.value)

        // Cancelled before the request starts
        let cancelledFirst = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.fetchAlerts()
        }
        await XCTAssertThrowsCancellation(try await cancelledFirst.value)
    }

    func testUnknownTripThrows() async throws {
        let client = try await FeedHarness.client(gtfs: runningTrip())

        do {
            _ = try await client.getTripDetails(tripId: "NOPE")
            XCTFail("expected notFound")
        } catch AuvasaError.notFound {
            // expected
        }
    }

    func testVehicleIsFoundWhenFeedsUseOtherTripIDs() {
        let trip = Trip(id: "RUN", routeId: "R1", serviceId: "WEEK", headsign: "Centro", directionId: 0)
        let update = TripUpdate(
            id: "U",
            trip: TripDescriptor(tripId: "RT_RUN", routeId: "R1"),
            vehicle: Vehicle(id: "BUS3"),
            stopTimeUpdates: [],
            timestamp: Date()
        )
        func position(_ vehicleId: String, tripId: String?, startTime: String? = nil) -> VehiclePosition {
            VehiclePosition(
                id: vehicleId,
                vehicle: Vehicle(id: vehicleId),
                trip: TripDescriptor(tripId: tripId, routeId: "R1", startTime: startTime),
                position: Coordinate(latitude: 41.65, longitude: -4.72),
                timestamp: Date()
            )
        }

        // By the update's trip ID
        XCTAssertEqual(
            AuvasaClient.vehicle(for: trip, firstDepartureTime: "10:00:00", update: update, in: [
                position("BUS1", tripId: "X"), position("BUS2", tripId: "RT_RUN")
            ])?.vehicle.id,
            "BUS2"
        )
        // By the update's vehicle
        XCTAssertEqual(
            AuvasaClient.vehicle(for: trip, firstDepartureTime: "10:00:00", update: update, in: [
                position("BUS1", tripId: "X"), position("BUS3", tripId: "Y")
            ])?.vehicle.id,
            "BUS3"
        )
        // By route and start time, with no update
        XCTAssertEqual(
            AuvasaClient.vehicle(for: trip, firstDepartureTime: "10:00:00", update: nil, in: [
                position("BUS1", tripId: "X", startTime: "09:30:00"), position(
                    "BUS4",
                    tripId: "Z",
                    startTime: "10:00:00"
                )
            ])?.vehicle.id,
            "BUS4"
        )
        XCTAssertNil(AuvasaClient.vehicle(
            for: trip,
            firstDepartureTime: nil,
            update: nil,
            in: [position("BUS1", tripId: "X")]
        ))
    }

    func testStopPredictionsMatchThroughStaticStopSequences() async throws {
        let fixture = runningTrip()
        let soon = Date().addingTimeInterval(240)
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: RealtimeFeed.tripUpdates([
            // The feed gives sequences only: RUN's sequence 3 is stop B
            .init(tripId: "RUN", stops: [.init(sequence: 3, time: soon)]),
            .init(tripId: "OTHER", stops: [.init(sequence: 2, time: soon.addingTimeInterval(600))]),
            // Already gone
            .init(tripId: "OLD", stops: [.init(stopId: "B", time: Date().addingTimeInterval(-300))])
        ]))
        let client = try await FeedHarness.client(gtfs: fixture)

        let atB = try await client.fetchTripUpdates(stopId: "B")
        XCTAssertEqual(atB.map(\.trip.tripId), ["RUN", "OLD"])

        let upcomingAtB = try await client.getRealtimeArrivals(stopId: "B", limit: 5)
        XCTAssertEqual(upcomingAtB.map(\.trip.tripId), ["RUN"])

        let atS = try await client.fetchTripUpdates(stopId: "S")
        XCTAssertEqual(atS.map(\.trip.tripId), ["OTHER"])
    }

    func testVehiclesFromAFrozenFeedOrSilentBusesAreDropped() async throws {
        try StubURLProtocol.set(FeedHarness.vehiclesPath, body: RealtimeFeed.vehicles([
            .init(id: "LIVE", tripId: "RUN", routeId: "R1"),
            .init(id: "SILENT", tripId: "OTHER", routeId: "R2", timestamp: Date().addingTimeInterval(-3_600))
        ]))
        let client = try await FeedHarness.client(gtfs: runningTrip())

        let vehicles = try await client.fetchVehiclePositions()
        XCTAssertEqual(vehicles.map(\.vehicle.id), ["LIVE"])
        let onR2 = try await client.fetchVehiclePositions(routeId: "R2")
        XCTAssertTrue(onR2.isEmpty)

        try StubURLProtocol.set(FeedHarness.vehiclesPath, body: RealtimeFeed.vehicles(
            [.init(id: "LIVE", tripId: "RUN", routeId: "R1")],
            generatedAt: Date().addingTimeInterval(-3_600)
        ))
        let frozen = try await FeedHarness.client(gtfs: runningTrip())
        let fromFrozenFeed = try await frozen.fetchVehiclePositions()
        XCTAssertTrue(fromFrozenFeed.isEmpty)
    }

    func testServerErrorsReachTheCaller() async throws {
        let client = try await FeedHarness.client(gtfs: runningTrip())

        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 408)
        await XCTAssertThrowsNetworkError(try await client.fetchTripUpdates()) { error in
            if case .timeout = error {
                return true
            }
            return false
        }

        // 502-504 are retried once, then reported
        StubURLProtocol.set(FeedHarness.vehiclesPath, status: 502)
        await XCTAssertThrowsNetworkError(try await client.fetchVehiclePositions()) { error in
            if case .serverError(statusCode: 502) = error {
                return true
            }
            return false
        }
        XCTAssertEqual(StubURLProtocol.requests(to: FeedHarness.vehiclesPath), 2)

        // A connection dropped while the app was suspended is retried once
        StubURLProtocol.fail(FeedHarness.alertsPath, with: .notConnectedToInternet)
        await XCTAssertThrowsNetworkError(try await client.fetchAlerts()) { error in
            if case .noConnection = error {
                return true
            }
            return false
        }
        XCTAssertEqual(StubURLProtocol.requests(to: FeedHarness.alertsPath), 2)
    }
}

private func XCTAssertThrowsNetworkError(
    _ expression: @autoclosure () async throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ matches: (NetworkError) -> Bool
) async {
    do {
        _ = try await expression()
        XCTFail("expected a NetworkError", file: file, line: line)
    } catch let error as NetworkError {
        XCTAssertTrue(matches(error), "unexpected \(error)", file: file, line: line)
    } catch {
        XCTFail("unexpected \(error)", file: file, line: line)
    }
}

private func XCTAssertThrowsCancellation(
    _ expression: @autoclosure () async throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("expected a CancellationError", file: file, line: line)
    } catch is CancellationError {
        // expected
    } catch {
        XCTFail("unexpected \(error)", file: file, line: line)
    }
}
