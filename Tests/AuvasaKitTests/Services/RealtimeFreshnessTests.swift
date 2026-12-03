import Foundation
import XCTest
@testable import AuvasaKit

final class RealtimeFreshnessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testStaleFeedIsRejected() {
        XCTAssertThrowsError(try RealtimeService.checkFreshness(now.addingTimeInterval(-600), now: now)) { error in
            XCTAssertEqual(error as? RealtimeError, .staleFeed(generatedAt: now.addingTimeInterval(-600)))
        }
        XCTAssertNoThrow(try RealtimeService.checkFreshness(now.addingTimeInterval(-60), now: now))
        XCTAssertNoThrow(try RealtimeService.checkFreshness(nil, now: now))
    }

    func testOldVehiclePositionsAreDropped() {
        func position(_ id: String, age: TimeInterval) -> VehiclePosition {
            VehiclePosition(
                id: id,
                vehicle: Vehicle(id: id),
                position: Coordinate(latitude: 41.65, longitude: -4.72),
                timestamp: now.addingTimeInterval(-age)
            )
        }
        let positions = [position("fresh", age: 30), position("old", age: 900)]
        XCTAssertEqual(RealtimeService.freshVehicles(positions, feedTime: now, now: now).map(\.id), ["fresh"])
        XCTAssertTrue(RealtimeService.freshVehicles(positions, feedTime: now.addingTimeInterval(-900), now: now)
            .isEmpty)
    }

    func testArrivalsAreDeduplicatedAndSorted() {
        let route = Route(id: "3", shortName: "3", longName: "", type: .bus)
        let trip = Trip(id: "a", routeId: "3", serviceId: "S", headsign: "X", directionId: 0)
        let twin = Trip(id: "b", routeId: "3", serviceId: "S", headsign: "X", directionId: 0)
        let arrivals = [
            Arrival(stopId: "1", route: route, trip: trip, scheduledTime: now.addingTimeInterval(600)),
            Arrival(stopId: "1", route: route, trip: twin, scheduledTime: now.addingTimeInterval(600)),
            Arrival(stopId: "1", route: route, trip: trip, scheduledTime: now.addingTimeInterval(60))
        ]
        let result = AuvasaClient.deduplicated(arrivals)
        XCTAssertEqual(result.map(\.scheduledTime), [now.addingTimeInterval(60), now.addingTimeInterval(600)])
    }
}
