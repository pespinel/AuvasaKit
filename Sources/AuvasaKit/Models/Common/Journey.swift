import Foundation

/// When a journey should happen
public enum JourneyTime: Sendable, Equatable {
    /// Leave at this time or later
    case departAt(Date)
    /// Get there by this time
    case arriveBy(Date)
}

/// Limits and preferences for planning journeys
public struct JourneyOptions: Sendable, Equatable {
    /// Furthest walk to the first stop and from the last one, in metres
    public var maxWalkDistance: Double
    /// Furthest walk between two stops to change buses, in metres
    public var maxTransferWalkDistance: Double
    /// Walking speed in metres per second
    public var walkingSpeed: Double
    /// Most bus changes in a journey
    public var maxTransfers: Int
    /// Time to change buses at the same stop, in seconds
    public var minTransferTime: TimeInterval
    /// Furthest walk offered as a journey on its own, in metres
    public var maxWalkOnlyDistance: Double
    /// How far after the start (or before the arrival) to look for buses, in seconds
    public var searchWindow: TimeInterval
    /// Use real-time estimates for journeys starting soon
    public var useRealtime: Bool
    /// How many departures to offer: each search after the first starts just after the previous
    /// best journey leaves (or, arriving by a time, just before it arrives)
    public var alternatives: Int

    public init(
        maxWalkDistance: Double = 800,
        maxTransferWalkDistance: Double = 400,
        walkingSpeed: Double = 1.2,
        maxTransfers: Int = 2,
        minTransferTime: TimeInterval = 60,
        maxWalkOnlyDistance: Double = 2_000,
        searchWindow: TimeInterval = 3 * 3_600,
        useRealtime: Bool = true,
        alternatives: Int = 3
    ) {
        self.maxWalkDistance = maxWalkDistance
        self.maxTransferWalkDistance = maxTransferWalkDistance
        self.walkingSpeed = walkingSpeed
        self.maxTransfers = maxTransfers
        self.minTransferTime = minTransferTime
        self.maxWalkOnlyDistance = maxWalkOnlyDistance
        self.searchWindow = searchWindow
        self.useRealtime = useRealtime
        self.alternatives = alternatives
    }

    public static let `default` = JourneyOptions()
}

/// A start or end of a leg: a stop, or a place given as coordinates
public enum JourneyPlace: Sendable, Equatable {
    case coordinate(Coordinate)
    case stop(Stop)

    public var coordinate: Coordinate {
        switch self {
        case .coordinate(let coordinate): coordinate
        case .stop(let stop): stop.coordinate
        }
    }
}

/// A walk between two places. Its distance is a straight line made a bit longer for streets;
/// apps can refine it with a walking route.
public struct JourneyWalk: Sendable, Equatable {
    public let from: JourneyPlace
    public let to: JourneyPlace
    public let distance: Double
    public let departure: Date
    public let arrival: Date
}

/// A ride on one bus
public struct JourneyRide: Sendable, Equatable {
    public let route: Route
    public let trip: Trip
    public let from: Stop
    public let to: Stop
    public let departure: Date
    public let arrival: Date
    /// The stops passed on the way, between `from` and `to`
    public let intermediateStops: [Stop]
    /// Whether the times include real-time estimates
    public let isRealtime: Bool

    /// Stops travelled, counting the one where you get off
    public var stopCount: Int {
        intermediateStops.count + 1
    }
}

/// One part of a journey
public enum JourneyLeg: Sendable, Equatable {
    case walk(JourneyWalk)
    case ride(JourneyRide)

    public var departure: Date {
        switch self {
        case .walk(let walk): walk.departure
        case .ride(let ride): ride.departure
        }
    }

    public var arrival: Date {
        switch self {
        case .walk(let walk): walk.arrival
        case .ride(let ride): ride.arrival
        }
    }
}

/// A way to get from one place to another: walks and bus rides in order
public struct Journey: Sendable, Equatable, Identifiable {
    public let legs: [JourneyLeg]

    public init(legs: [JourneyLeg]) {
        self.legs = legs
    }

    public var id: String {
        legs.map { leg in
            switch leg {
            case .walk(let walk): "walk@\(Int(walk.departure.timeIntervalSince1970))"
            case .ride(let ride): "\(ride.trip.id)@\(ride.from.id)-\(ride.to.id)"
            }
        }
        .joined(separator: "|")
    }

    public var departure: Date {
        legs.first?.departure ?? .distantPast
    }

    public var arrival: Date {
        legs.last?.arrival ?? .distantPast
    }

    public var duration: TimeInterval {
        arrival.timeIntervalSince(departure)
    }

    public var rides: [JourneyRide] {
        legs.compactMap { leg in
            if case .ride(let ride) = leg {
                return ride
            }
            return nil
        }
    }

    /// Bus changes: one fewer than the rides
    public var transfers: Int {
        max(0, rides.count - 1)
    }

    /// Metres walked in all
    public var walkingDistance: Double {
        legs.reduce(0) { total, leg in
            if case .walk(let walk) = leg {
                return total + walk.distance
            }
            return total
        }
    }

    /// Whether any ride's times include real-time estimates
    public var isRealtime: Bool {
        rides.contains { $0.isRealtime }
    }
}
