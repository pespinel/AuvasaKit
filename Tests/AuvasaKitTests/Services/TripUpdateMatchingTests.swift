import Foundation
import XCTest
@testable import AuvasaKit

final class TripUpdateMatchingTests: XCTestCase {
    private let client = AuvasaClient()
    private let trip = Trip(id: "L3A7_L3A3_7", routeId: "3", serviceId: "LAB")

    private func update(tripId: String, routeId: String = "3", startTime: String) -> TripUpdate {
        TripUpdate(
            id: tripId,
            trip: TripDescriptor(tripId: tripId, routeId: routeId, startTime: startTime),
            stopTimeUpdates: [StopTimeUpdate(stopSequence: 24, arrival: TimeEvent(time: Date()))],
            timestamp: Date()
        )
    }

    func testMatchesByExactTripId() {
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            in: [update(tripId: "L3A7_L3A3_8", startTime: "12:20:00"), update(tripId: trip.id, startTime: "11:30:00")]
        )
        XCTAssertEqual(match?.trip.tripId, trip.id)
    }

    func testMatchesByRouteAndStartTimeWhenTripIdsDiffer() {
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            in: [update(tripId: "other-id", startTime: "11:30:00")]
        )
        XCTAssertEqual(match?.trip.tripId, "other-id")
    }

    func testDoesNotBorrowAnotherTripOfTheSameRoute() {
        // Same route, same stop sequence, different departure: a different bus.
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            in: [update(tripId: "L3A7_L3A3_9", startTime: "12:30:00")]
        )
        XCTAssertNil(match)
    }

    func testDoesNotMatchStartTimeOnAnotherRoute() {
        let match = client.findMatchingTripUpdate(
            for: trip,
            firstDepartureTime: "11:30:00",
            in: [update(tripId: "other-id", routeId: "8", startTime: "11:30:00")]
        )
        XCTAssertNil(match)
    }
}
