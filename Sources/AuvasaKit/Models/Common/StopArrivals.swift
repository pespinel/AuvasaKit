import Foundation

/// Whether real-time data was used for a set of arrivals
public enum RealtimeStatus: Sendable, Equatable {
    /// The trip updates feed answered and is fresh. `feedTime` is when the feed was generated, when
    /// it says so.
    case available(feedTime: Date?)

    /// The feed failed, timed out or is stale: the arrivals are the timetable only
    case unavailable

    public var isAvailable: Bool {
        if case .available = self {
            return true
        }
        return false
    }
}

/// Upcoming arrivals at a stop and whether they include real-time data
public struct StopArrivals: Sendable, Equatable {
    /// Soonest first
    public let arrivals: [Arrival]

    public let realtime: RealtimeStatus

    public init(arrivals: [Arrival], realtime: RealtimeStatus) {
        self.arrivals = arrivals
        self.realtime = realtime
    }
}
