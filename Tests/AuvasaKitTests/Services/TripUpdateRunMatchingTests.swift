import Foundation
import XCTest
@testable import AuvasaKit

final class TripUpdateRunMatchingTests: XCTestCase {
    private let client = AuvasaClient()
    private let trip = Trip(id: "L3A7_L3A3_7", routeId: "3", serviceId: "LAB", directionId: 0)

    private func update(tripId: String, startTime: String = "11:30:00", startDate: String? = nil, direction: Int? = nil)
        -> TripUpdate
    {
        TripUpdate(
            id: tripId,
            trip: TripDescriptor(
                tripId: tripId,
                routeId: "3",
                directionId: direction,
                startTime: startTime,
                startDate: startDate
            ),
            stopTimeUpdates: [],
            timestamp: Date()
        )
    }

    func testExactTripIdOfAnotherServiceDateIsNotThisRun() {
        // After midnight the same trip ID runs on two service days
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            serviceDate: "20261202",
            in: [update(tripId: trip.id, startDate: "20261201")]
        )
        XCTAssertNil(match)
    }

    func testStartTimeFallbackRequiresTheSameDirection() {
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            serviceDate: "20261201",
            in: [update(tripId: "other", direction: 1), update(tripId: "right", direction: 0)]
        )
        XCTAssertEqual(match?.trip.tripId, "right")
    }

    func testUpdatesWithoutDateOrDirectionStillMatch() {
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            serviceDate: "20261201",
            in: [update(tripId: "other")]
        )
        XCTAssertEqual(match?.trip.tripId, "other")
    }
}
