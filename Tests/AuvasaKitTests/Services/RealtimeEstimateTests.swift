import Foundation
import XCTest
@testable import AuvasaKit

/// How a trip update turns into the estimate for one scheduled visit
final class RealtimeEstimateTests: XCTestCase {
    private let client = AuvasaClient()
    private let serviceDay: Date = {
        var components = DateComponents(year: 2_026, month: 12, day: 1)
        components.timeZone = TimeZone(identifier: "Europe/Madrid")
        return TransitClock.calendar.date(from: components) ?? Date.distantPast
    }()

    /// A loop trip: stop "S" is visited at sequences 2 and 4, five minutes apart per stop
    private let stopTimes = [
        StopTime(tripId: "T", arrivalTime: "10:00:00", departureTime: "10:00:00", stopId: "A", stopSequence: 1),
        StopTime(tripId: "T", arrivalTime: "10:05:00", departureTime: "10:05:00", stopId: "S", stopSequence: 2),
        StopTime(tripId: "T", arrivalTime: "10:10:00", departureTime: "10:10:00", stopId: "B", stopSequence: 3),
        StopTime(tripId: "T", arrivalTime: "10:15:00", departureTime: "10:15:00", stopId: "S", stopSequence: 4),
        StopTime(tripId: "T", arrivalTime: "10:20:00", departureTime: "10:20:00", stopId: "C", stopSequence: 5)
    ]

    private func scheduled(_ sequence: Int) -> Date {
        let stopTime = stopTimes.first { $0.stopSequence == sequence }
        return TransitClock.date(gtfsTime: stopTime?.departureTime ?? "", serviceDay: serviceDay) ?? Date.distantPast
    }

    private func estimate(at sequence: Int, _ updates: [StopTimeUpdate], tripDelay: Int? = nil) -> RealtimeEstimate {
        let update = TripUpdate(
            id: "T",
            trip: TripDescriptor(tripId: "T", routeId: "3"),
            stopTimeUpdates: updates,
            delay: tripDelay,
            timestamp: Date()
        )
        return client.realtimeEstimate(
            for: stopTimes[sequence - 1],
            scheduledDate: scheduled(sequence),
            tripStopTimes: stopTimes,
            serviceDay: serviceDay,
            update: update
        )
    }

    private func late(_ seconds: Int, at sequence: Int) -> RealtimeEstimate {
        .estimate(time: scheduled(sequence).addingTimeInterval(TimeInterval(seconds)), delay: seconds)
    }

    func testOwnUpdateWithDelay() {
        let result = estimate(at: 3, [StopTimeUpdate(stopSequence: 3, departure: TimeEvent(delay: 120))])
        XCTAssertEqual(result, late(120, at: 3))
    }

    func testOwnUpdateWithTimeOnly() {
        let time = scheduled(3).addingTimeInterval(90)
        let result = estimate(at: 3, [StopTimeUpdate(stopSequence: 3, arrival: TimeEvent(time: time))])
        XCTAssertEqual(result, late(90, at: 3))
    }

    func testLoopRouteUsesTheUpdateOfItsOwnVisit() {
        let updates = [
            StopTimeUpdate(stopSequence: 2, stopId: "S", departure: TimeEvent(delay: 60)),
            StopTimeUpdate(stopSequence: 4, stopId: "S", departure: TimeEvent(delay: 300))
        ]
        XCTAssertEqual(estimate(at: 4, updates), late(300, at: 4))
        XCTAssertEqual(estimate(at: 2, updates), late(60, at: 2))
    }

    func testDelayOfAnEarlierStopCarriesForward() {
        let result = estimate(at: 4, [StopTimeUpdate(stopSequence: 2, departure: TimeEvent(delay: 180))])
        XCTAssertEqual(result, late(180, at: 4))
    }

    func testDelayCarriedFromAnEarlierStopGivenAsTime() {
        let time = scheduled(2).addingTimeInterval(240)
        let result = estimate(at: 5, [StopTimeUpdate(stopSequence: 2, departure: TimeEvent(time: time))])
        XCTAssertEqual(result, late(240, at: 5))
    }

    func testNoDataStopsPropagation() {
        let updates = [
            StopTimeUpdate(stopSequence: 2, departure: TimeEvent(delay: 180)),
            StopTimeUpdate(stopSequence: 3, scheduleRelationship: .noData)
        ]
        XCTAssertEqual(estimate(at: 4, updates), RealtimeEstimate.none)
    }

    func testSkippedStopHasNoArrival() {
        let result = estimate(at: 3, [StopTimeUpdate(stopSequence: 3, scheduleRelationship: .skipped)])
        XCTAssertEqual(result, .skipped)
    }

    func testSkippedEarlierStopDoesNotBlockPropagation() {
        let updates = [
            StopTimeUpdate(stopSequence: 2, departure: TimeEvent(delay: 120)),
            StopTimeUpdate(stopSequence: 3, scheduleRelationship: .skipped)
        ]
        XCTAssertEqual(estimate(at: 4, updates), late(120, at: 4))
    }

    func testUpdatesOnlyForLaterStopsMeanTheBusHasPassed() {
        let updates = [
            StopTimeUpdate(stopSequence: 4, departure: TimeEvent(delay: 60)),
            StopTimeUpdate(stopSequence: 5, departure: TimeEvent(delay: 60))
        ]
        XCTAssertEqual(estimate(at: 2, updates), .passed)
    }

    func testTripLevelDelayWhenThereAreNoStopUpdates() {
        XCTAssertEqual(estimate(at: 3, [], tripDelay: 150), late(150, at: 3))
    }

    func testNoUpdateMeansSchedule() {
        let result = client.realtimeEstimate(
            for: stopTimes[0],
            scheduledDate: scheduled(1),
            tripStopTimes: stopTimes,
            serviceDay: serviceDay,
            update: nil
        )
        XCTAssertEqual(result, RealtimeEstimate.none)
    }

    func testStopIdIsUsedWhenTheFeedGivesNoSequence() {
        let result = estimate(at: 3, [StopTimeUpdate(stopId: "B", departure: TimeEvent(delay: 45))])
        XCTAssertEqual(result, late(45, at: 3))
    }

    func testUpdateWithoutTimesOrDelayMeansSchedule() {
        // An update for this trip that says nothing about times: neither stop times nor a trip delay
        XCTAssertEqual(estimate(at: 3, []), RealtimeEstimate.none)
    }
}
