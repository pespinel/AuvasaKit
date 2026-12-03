import Foundation
import XCTest
@testable import AuvasaKit

/// Journeys planned end to end over a small network laid out along a north-south avenue: O near
/// the origin, M and X on the way, Y a short walk from X, D near the destination. Stops are about a
/// kilometre apart, so only the X–Y transfer can be walked.
final class JourneyPlannerTests: XCTestCase {
    private static let stops = [
        "O,1,Origen,41.600,-4.700",
        "M,2,Medio,41.620,-4.700",
        "X,3,Cruce,41.640,-4.700",
        "Y,4,Cruce Este,41.6412,-4.700",
        "D,5,Destino,41.660,-4.700"
    ]
    private let origin = Coordinate(latitude: 41.598, longitude: -4.700)
    private let destination = Coordinate(latitude: 41.662, longitude: -4.700)

    override func setUp() {
        StubURLProtocol.reset()
        // No real-time unless a test says otherwise
        StubURLProtocol.set(FeedHarness.tripUpdatesPath, status: 503)
    }

    private static func madrid(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        let components = DateComponents(year: 2_026, month: 12, day: day, hour: hour, minute: minute, second: second)
        return TransitClock.calendar.date(from: components) ?? .distantPast
    }

    private func client(_ trips: [GTFSFixture.TripSpec]) async throws -> AuvasaClient {
        try await FeedHarness.client(gtfs: GTFSFixture(trips: trips, stops: Self.stops))
    }

    private func plan(
        _ client: AuvasaClient,
        _ time: JourneyTime,
        from: Coordinate? = nil,
        to: Coordinate? = nil,
        now: Date? = nil
    ) async throws -> [Journey] {
        try await client.planJourney(
            from: from ?? origin,
            to: to ?? destination,
            time: time,
            options: .default,
            now: now ?? Self.madrid(1, 8, 0)
        )
    }

    /// "trip: from→to" for each ride
    private static func rides(_ journey: Journey) -> [String] {
        journey.rides.map { "\($0.trip.id): \($0.from.id)→\($0.to.id)" }
    }

    func testDirectTripWithWalksAtBothEnds() async throws {
        let client = try await client([
            .init(id: "BUS", route: "R1", stops: [("O", "10:05:00"), ("M", "10:15:00"), ("D", "10:25:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        let journey = try XCTUnwrap(journeys.first)
        XCTAssertEqual(journeys.count, 1)
        XCTAssertEqual(Self.rides(journey), ["BUS: O→D"])
        XCTAssertEqual(journey.transfers, 0)
        XCTAssertEqual(journey.legs.count, 3)
        guard case .walk(let first) = journey.legs.first, case .walk(let last) = journey.legs.last else {
            return XCTFail("walks at both ends")
        }
        XCTAssertEqual(first.arrival, Self.madrid(2, 10, 5), "the first walk ends as the bus leaves")
        XCTAssertEqual(last.departure, Self.madrid(2, 10, 25))
        XCTAssertGreaterThan(last.distance, 200)
        let ride = try XCTUnwrap(journey.rides.first)
        XCTAssertEqual(ride.intermediateStops.map(\.id), ["M"])
        XCTAssertEqual(ride.stopCount, 2)
        XCTAssertEqual(ride.route.id, "R1")
        XCTAssertFalse(journey.isRealtime)
        XCTAssertEqual(journey.walkingDistance, first.distance + last.distance, accuracy: 0.1)
    }

    func testFasterJourneyWithATransferComesFirstAndTheDirectOneStays() async throws {
        let client = try await client([
            .init(id: "SLOW", route: "R1", stops: [("O", "10:05:00"), ("M", "10:30:00"), ("D", "10:50:00")]),
            .init(id: "FEED", route: "R1", stops: [("O", "10:06:00"), ("X", "10:12:00")]),
            .init(id: "FAST", route: "R2", stops: [("X", "10:15:00"), ("D", "10:25:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        XCTAssertEqual(journeys.map(Self.rides), [["FEED: O→X", "FAST: X→D"], ["SLOW: O→D"]])
        XCTAssertEqual(journeys.map(\.transfers), [1, 0])
    }

    func testChangingBusesLeavesTimeToChange() async throws {
        let client = try await client([
            .init(id: "FEED", route: "R1", stops: [("O", "10:06:00"), ("X", "10:12:00")]),
            // Leaves 30 s after the first bus arrives: too tight
            .init(id: "TIGHT", route: "R2", stops: [("X", "10:12:30"), ("D", "10:20:00")]),
            .init(id: "NEXT", route: "R2", stops: [("X", "10:16:00"), ("D", "10:26:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        XCTAssertEqual(journeys.map(Self.rides), [["FEED: O→X", "NEXT: X→D"]])
    }

    func testTransferCanBeWalkedToANearbyStop() async throws {
        let client = try await client([
            .init(id: "FEED", route: "R1", stops: [("O", "10:06:00"), ("X", "10:12:00")]),
            .init(id: "EAST", route: "R2", stops: [("Y", "10:16:00"), ("D", "10:22:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        let journey = try XCTUnwrap(journeys.first)
        XCTAssertEqual(Self.rides(journey), ["FEED: O→X", "EAST: Y→D"])
        let walks = journey.legs.compactMap { leg -> JourneyWalk? in
            if case .walk(let walk) = leg {
                return walk
            }
            return nil
        }
        XCTAssertEqual(walks.count, 3)
        XCTAssertEqual(walks[1].from, .stop(journey.rides[0].to))
        XCTAssertEqual(walks[1].to, .stop(journey.rides[1].from))
        XCTAssertEqual(walks[1].departure, Self.madrid(2, 10, 12))
        XCTAssertLessThan(walks[1].arrival, Self.madrid(2, 10, 16))
    }

    func testArriveByTakesTheLatestBusThatMakesIt() async throws {
        let client = try await client([
            .init(id: "EARLY", route: "R1", stops: [("O", "09:30:00"), ("D", "09:50:00")]),
            .init(id: "LATE", route: "R1", stops: [("O", "10:00:00"), ("D", "10:20:00")]),
            .init(id: "TOO_LATE", route: "R1", stops: [("O", "10:30:00"), ("D", "10:50:00")])
        ])

        let journeys = try await plan(client, .arriveBy(Self.madrid(2, 10, 30)))

        let journey = try XCTUnwrap(journeys.first)
        XCTAssertEqual(Self.rides(journey), ["LATE: O→D"])
        XCTAssertLessThanOrEqual(journey.arrival, Self.madrid(2, 10, 30))
        XCTAssertEqual(journey.legs.count, 3)
    }

    func testArriveByWithATransfer() async throws {
        let client = try await client([
            .init(id: "FEED", route: "R1", stops: [("O", "10:06:00"), ("M", "10:09:00"), ("X", "10:12:00")]),
            .init(id: "EAST", route: "R2", stops: [("Y", "10:16:00"), ("D", "10:22:00")]),
            .init(id: "FAST", route: "R2", stops: [("X", "10:14:00"), ("D", "10:21:00")])
        ])

        let journeys = try await plan(client, .arriveBy(Self.madrid(2, 10, 40)))

        let rides = journeys.map(Self.rides)
        XCTAssertTrue(rides.contains(["FEED: O→X", "FAST: X→D"]), "\(rides)")
        let journey = try XCTUnwrap(journeys.first { $0.rides.count == 2 })
        XCTAssertEqual(journey.rides[0].intermediateStops.map(\.id), ["M"])
        XCTAssertTrue(journey.legs.first.map {
            if case .walk = $0 {
                true
            } else {
                false
            }
        } ?? false)
    }

    func testTripsAfterMidnightBelongToThePreviousServiceDay() async throws {
        let client = try await client([
            .init(id: "OWL", route: "R1", stops: [("O", "24:05:00"), ("D", "24:25:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(3, 0, 0)))

        let journey = try XCTUnwrap(journeys.first)
        XCTAssertEqual(Self.rides(journey), ["OWL: O→D"])
        XCTAssertEqual(journey.rides.first?.departure, Self.madrid(3, 0, 5))
    }

    func testNoServiceMeansNoJourney() async throws {
        let client = try await client([
            .init(id: "HOLIDAY", route: "R1", service: "NEVER", stops: [("O", "10:05:00"), ("D", "10:25:00")]),
            .init(id: "BEFORE", route: "R1", stops: [("O", "09:00:00"), ("D", "09:20:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        XCTAssertEqual(journeys, [])
    }

    func testShortDistancesCanBeWalked() async throws {
        let client = try await client([
            .init(id: "BUS", route: "R1", stops: [("O", "10:05:00"), ("M", "10:15:00")])
        ])
        let near = Coordinate(latitude: 41.6075, longitude: -4.700)

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)), to: near)

        let walk = try XCTUnwrap(journeys.first { $0.rides.isEmpty })
        XCTAssertEqual(walk.departure, Self.madrid(2, 10, 0))
        XCTAssertEqual(walk.walkingDistance, PlannerTimetable.walkingDistance(origin, near), accuracy: 0.1)
        XCTAssertEqual(walk.transfers, 0)
    }

    func testDelayedBusMissesTheConnectionAndCanceledBusIsSkipped() async throws {
        let now = Date()
        let serviceDay = TransitClock.serviceDay(containing: now)
        func at(_ minutes: Double) -> String {
            TransitClock.gtfsTime(of: now.addingTimeInterval(minutes * 60), serviceDay: serviceDay)
        }
        let client = try await client([
            .init(id: "FEED", route: "R1", stops: [("O", at(6)), ("X", at(12))]),
            .init(id: "CONNECT", route: "R2", stops: [("X", at(14)), ("D", at(20))]),
            .init(id: "GONE", route: "R2", stops: [("X", at(18)), ("D", at(24))]),
            .init(id: "LATER", route: "R2", stops: [("X", at(30)), ("D", at(36))])
        ])
        try StubURLProtocol.set(FeedHarness.tripUpdatesPath, body: RealtimeFeed.tripUpdates([
            .init(tripId: "FEED", delay: 240),
            .init(tripId: "GONE", canceled: true),
            // Only its last stop has news: the first keeps its timetable
            .init(tripId: "LATER", stops: [.init(sequence: 2, delay: 0)])
        ]))

        let journeys = try await plan(client, .departAt(now), now: now)

        let journey = try XCTUnwrap(journeys.first { $0.rides.count == 2 })
        XCTAssertEqual(Self.rides(journey), ["FEED: O→X", "LATER: X→D"])
        XCTAssertTrue(journey.rides[0].isRealtime)
        XCTAssertTrue(journey.isRealtime)
        let scheduledFeedArrival = try XCTUnwrap(TransitClock.date(gtfsTime: at(12), serviceDay: serviceDay))
        XCTAssertEqual(journey.rides[0].arrival, scheduledFeedArrival.addingTimeInterval(240))
    }

    func testFailingRealtimeFallsBackToTheTimetable() async throws {
        let now = Date()
        let serviceDay = TransitClock.serviceDay(containing: now)
        let departure = TransitClock.gtfsTime(of: now.addingTimeInterval(300), serviceDay: serviceDay)
        let arrival = TransitClock.gtfsTime(of: now.addingTimeInterval(1_500), serviceDay: serviceDay)
        let client = try await client([
            .init(id: "BUS", route: "R1", stops: [("O", departure), ("D", arrival)])
        ])

        let journeys = try await plan(client, .departAt(now), now: now)

        XCTAssertEqual(journeys.map(Self.rides), [["BUS: O→D"]])
        XCTAssertFalse(journeys[0].isRealtime)
    }

    func testStaticDataUpdateRefreshesThePlannerTimetable() async throws {
        let client = try await client([
            .init(id: "OLD", route: "R1", stops: [("O", "10:05:00"), ("D", "10:25:00")])
        ])
        _ = try await plan(client, .departAt(Self.madrid(2, 10, 0)))
        let newData = try GTFSFixture(
            trips: [.init(id: "NEW", route: "R1", stops: [("O", "10:07:00"), ("D", "10:27:00")])],
            stops: Self.stops
        ).zip()
        StubURLProtocol.set("/gtfs", body: newData)
        URLProtocol.registerClass(StubURLProtocol.self)
        defer { URLProtocol.unregisterClass(StubURLProtocol.self) }

        try await client.updateStaticData()
        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        XCTAssertEqual(journeys.map(Self.rides), [["NEW: O→D"]])
    }

    func testJourneyModel() {
        let stop = Stop(id: "S", name: "S", coordinate: origin)
        let walk = JourneyLeg.walk(JourneyWalk(
            from: .coordinate(origin),
            to: .stop(stop),
            distance: 100,
            departure: Self.madrid(2, 10, 0),
            arrival: Self.madrid(2, 10, 2)
        ))
        let journey = Journey(legs: [walk])
        XCTAssertEqual(journey.duration, 120)
        XCTAssertEqual(journey.walkingDistance, 100)
        XCTAssertEqual(journey.transfers, 0)
        XCTAssertEqual(JourneyPlace.stop(stop).coordinate, origin)
        XCTAssertEqual(Journey(legs: []).departure, .distantPast)
        XCTAssertEqual(Journey(legs: []).arrival, .distantPast)
        XCTAssertEqual(JourneyOptions.default, JourneyOptions())
    }

    func testWalkingOnFromAnotherStopIsOneWalk() async throws {
        let client = try await client([
            .init(id: "FEED", route: "R1", stops: [("O", "10:06:00"), ("X", "10:12:00")])
        ])
        // Past Y, too far to walk from X directly
        let beyondY = Coordinate(latitude: 41.6466, longitude: -4.700)

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)), to: beyondY)

        let journey = try XCTUnwrap(journeys.first { !$0.rides.isEmpty })
        XCTAssertEqual(journey.legs.count, 3)
        guard case .walk(let last) = journey.legs.last else { return XCTFail("ends walking") }
        XCTAssertEqual(last.from, .stop(journey.rides[0].to))
        XCTAssertEqual(last.to, .coordinate(beyondY))
        let stopX = journey.rides[0].to.coordinate
        let stopY = Coordinate(latitude: 41.6412, longitude: -4.700)
        let throughY = PlannerTimetable.walkingDistance(stopX, stopY) + PlannerTimetable.walkingDistance(stopY, beyondY)
        XCTAssertEqual(last.distance, throughY, accuracy: 0.1)
    }

    func testPublicPlannerUsesTheCurrentTime() async throws {
        let client = try await client([])

        let journeys = try await client.planJourney(from: origin, to: destination, time: .departAt(Date()))

        XCTAssertEqual(journeys, [])
    }

    func testTiesGoToFewerTransfersThenLessWalking() {
        let stops = (0..<3).map { Stop(id: "\($0)", name: "\($0)", coordinate: origin) }
        let route = Route(id: "R", shortName: "R", longName: "", type: .bus)
        func ride(_ trip: String, _ from: Int, _ to: Int, _ start: Int, _ end: Int) -> JourneyLeg {
            .ride(JourneyRide(
                route: route,
                trip: Trip(id: trip, routeId: "R", serviceId: "WEEK"),
                from: stops[from],
                to: stops[to],
                departure: Self.madrid(2, 10, start),
                arrival: Self.madrid(2, 10, end),
                intermediateStops: [],
                isRealtime: false
            ))
        }
        func walk(_ meters: Double, _ start: Int, _ end: Int) -> JourneyLeg {
            .walk(JourneyWalk(
                from: .coordinate(origin),
                to: .stop(stops[0]),
                distance: meters,
                departure: Self.madrid(2, 10, start),
                arrival: Self.madrid(2, 10, end)
            ))
        }
        let transfer = Journey(legs: [ride("A", 0, 1, 0, 10), ride("B", 1, 2, 12, 20)])
        let longWalk = Journey(legs: [walk(500, 0, 5), ride("C", 0, 2, 5, 20)])
        let shortWalk = Journey(legs: [walk(100, 0, 5), ride("D", 0, 2, 5, 20)])

        let ordered = AuvasaClient.ordered(
            [transfer, longWalk, shortWalk, shortWalk],
            for: .departAt(Self.madrid(2, 10, 0))
        )

        XCTAssertEqual(ordered, [shortWalk, longWalk, transfer])
    }

    func testEarlierBusesThatMakeTheSameConnectionAreNotOffered() async throws {
        let client = try await client([
            .init(id: "FIRST", route: "R1", stops: [("O", "10:05:00"), ("X", "10:10:00")]),
            .init(id: "SECOND", route: "R1", stops: [("O", "10:20:00"), ("X", "10:25:00")]),
            // The only bus on from X, which both make
            .init(id: "ON", route: "R2", stops: [("X", "10:40:00"), ("D", "10:50:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        XCTAssertEqual(journeys.map(Self.rides), [["SECOND: O→X", "ON: X→D"]])
    }

    func testATransferMustSaveTime() async throws {
        let client = try await client([
            .init(id: "DIRECT", route: "R1", stops: [("O", "10:05:00"), ("D", "10:30:00")]),
            .init(id: "FEED", route: "R1", stops: [("O", "10:05:30"), ("X", "10:12:00")]),
            // Two minutes sooner for a change of bus: not worth it
            .init(id: "ON", route: "R2", stops: [("X", "10:15:00"), ("D", "10:28:00")])
        ])

        let journeys = try await plan(client, .departAt(Self.madrid(2, 10, 0)))

        XCTAssertEqual(journeys.map(Self.rides), [["DIRECT: O→D"]])
    }

    func testOfTwoAlikeJourneysTheOneWithLessWalkingStays() {
        let stop = Stop(id: "S", name: "S", coordinate: origin)
        func walking(_ meters: Double) -> Journey {
            let walk = JourneyWalk(
                from: .coordinate(origin),
                to: .stop(stop),
                distance: meters,
                departure: Self.madrid(2, 10, 0),
                arrival: Self.madrid(2, 10, 5)
            )
            return Journey(legs: [.walk(walk)])
        }

        XCTAssertEqual(AuvasaClient.worthTaking([walking(500), walking(300)]), [walking(300)])
    }
}
