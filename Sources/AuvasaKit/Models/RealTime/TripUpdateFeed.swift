import Foundation

/// The trip updates of a GTFS-RT feed and when the feed was generated
public struct TripUpdateFeed: Sendable, Equatable {
    public let updates: [TripUpdate]

    /// Header timestamp of the feed, when it has one
    public let timestamp: Date?

    public init(updates: [TripUpdate], timestamp: Date?) {
        self.updates = updates
        self.timestamp = timestamp
    }
}

/// Errors about the content of real-time feeds
public enum RealtimeError: Error, LocalizedError, Sendable, Equatable {
    /// The server keeps serving a feed generated too long ago: its predictions are not live
    case staleFeed(generatedAt: Date)

    public var errorDescription: String? {
        switch self {
        case .staleFeed(let date):
            "Real-time feed is stale (generated at \(date))"
        }
    }
}
