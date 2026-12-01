import Foundation

/// Service for fetching GTFS Real-Time data
public actor RealtimeService {
    /// A feed older than this is treated as unavailable: the server is serving frozen data
    public static let maxFeedAge: TimeInterval = 180

    /// Vehicle positions older than this are dropped
    public static let maxVehicleAge: TimeInterval = 300

    /// Screens polling the same feed share one download within this window
    static let cacheLifetime: TimeInterval = 10

    private let apiClient: APIClient
    private let parser: ProtobufParser
    private let scheduleService: ScheduleService

    private var tripUpdatesCache: (date: Date, feed: TripUpdateFeed)?
    private var tripUpdatesInFlight: Task<TripUpdateFeed, Error>?
    private var vehiclesCache: (date: Date, positions: [VehiclePosition])?
    private var vehiclesInFlight: Task<[VehiclePosition], Error>?

    /// Creates a new real-time service
    /// - Parameters:
    ///   - apiClient: The API client to use for network requests
    ///   - scheduleService: Schedule service for accessing GTFS static data
    ///   - endpointConfiguration: API endpoint configuration (default: .default)
    public init(
        apiClient: APIClient? = nil,
        scheduleService: ScheduleService,
        endpointConfiguration: APIEndpointConfiguration = .default
    ) {
        self.apiClient = apiClient ?? APIClient(endpointConfiguration: endpointConfiguration)
        self.parser = ProtobufParser()
        self.scheduleService = scheduleService
    }

    // MARK: - Vehicle Positions

    /// Fetches all current vehicle positions
    /// - Returns: Array of vehicle positions
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchVehiclePositions() async throws -> [VehiclePosition] {
        if let cache = vehiclesCache, Date().timeIntervalSince(cache.date) < Self.cacheLifetime {
            return cache.positions
        }
        if let task = vehiclesInFlight {
            return try await task.value
        }
        let task = Task { [apiClient, parser] in
            let feed = try await parser.parseVehiclePositionFeed(apiClient.fetch(from: .vehiclePositions))
            return Self.freshVehicles(feed.items, feedTime: feed.timestamp, now: Date())
        }
        vehiclesInFlight = task
        defer { vehiclesInFlight = nil }
        let positions = try await task.value
        vehiclesCache = (Date(), positions)
        return positions
    }

    /// Positions recent enough to show: none from a frozen feed, and no vehicle that stopped reporting
    nonisolated static func freshVehicles(
        _ positions: [VehiclePosition],
        feedTime: Date?,
        now: Date
    ) -> [VehiclePosition] {
        if let feedTime, now.timeIntervalSince(feedTime) > maxFeedAge {
            return []
        }
        return positions.filter { now.timeIntervalSince($0.timestamp) <= maxVehicleAge }
    }

    /// Fetches vehicle positions filtered by route
    /// - Parameter routeId: The route ID to filter by
    /// - Returns: Array of vehicle positions for the specified route
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchVehiclePositions(routeId: String) async throws -> [VehiclePosition] {
        let positions = try await fetchVehiclePositions()
        return positions.filter { position in
            position.trip?.routeId == routeId
        }
    }

    /// Finds vehicles near a specific coordinate
    /// - Parameters:
    ///   - coordinate: The center coordinate
    ///   - radiusMeters: The search radius in meters
    /// - Returns: Array of vehicle positions within the radius
    /// - Throws: NetworkError or ParsingError if the request fails
    public func findNearbyVehicles(
        coordinate: Coordinate,
        radiusMeters: Double
    ) async throws -> [VehiclePosition] {
        let positions = try await fetchVehiclePositions()
        return positions.filter { position in
            coordinate.distance(to: position.position) <= radiusMeters
        }
    }

    // MARK: - Trip Updates

    /// Fetches all current trip updates
    /// - Returns: Array of trip updates
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchTripUpdates() async throws -> [TripUpdate] {
        try await fetchTripUpdateFeed().updates
    }

    /// Trip updates and the time the feed was generated. Concurrent callers share one download, and
    /// a feed older than ``maxFeedAge`` throws ``RealtimeError/staleFeed(generatedAt:)``.
    public func fetchTripUpdateFeed() async throws -> TripUpdateFeed {
        if let cache = tripUpdatesCache, Date().timeIntervalSince(cache.date) < Self.cacheLifetime {
            return cache.feed
        }
        if let task = tripUpdatesInFlight {
            return try await task.value
        }
        let task = Task { [apiClient, parser] in
            let parsed = try await parser.parseTripUpdateFeed(apiClient.fetch(from: .tripUpdates))
            try Self.checkFreshness(parsed.timestamp, now: Date())
            return TripUpdateFeed(updates: parsed.items, timestamp: parsed.timestamp)
        }
        tripUpdatesInFlight = task
        defer { tripUpdatesInFlight = nil }
        let feed = try await task.value
        tripUpdatesCache = (Date(), feed)
        return feed
    }

    nonisolated static func checkFreshness(_ feedTime: Date?, now: Date) throws {
        if let feedTime, now.timeIntervalSince(feedTime) > maxFeedAge {
            throw RealtimeError.staleFeed(generatedAt: feedTime)
        }
    }

    /// Trip updates with a prediction for a stop. The AUVASA feed gives stop sequences, not stop
    /// IDs, so they are matched through the static stop times of each trip at the stop.
    public func fetchTripUpdates(stopId: String) async throws -> [TripUpdate] {
        let updates = try await fetchTripUpdates()
        let sequences = try await stopSequencesByTrip(at: stopId)
        return updates.filter { update in
            update.stopTimeUpdates.contains { stopUpdate in
                Self.isUpdate(stopUpdate, forStop: stopId, tripId: update.trip.tripId, sequences: sequences)
            }
        }
    }

    /// Real-time predictions for a stop, soonest first. Uses the departure time, or the arrival
    /// time where the feed gives only that (the first stop has only a departure).
    public func fetchRealtimeArrivals(stopId: String, limit: Int = 10) async throws -> [TripUpdate] {
        let updates = try await fetchTripUpdates()
        let sequences = try await stopSequencesByTrip(at: stopId)
        let now = Date()

        let upcoming: [(update: TripUpdate, time: Date)] = updates.compactMap { update in
            let time = update.stopTimeUpdates
                .first { Self.isUpdate($0, forStop: stopId, tripId: update.trip.tripId, sequences: sequences) }
                .flatMap { ($0.departure ?? $0.arrival)?.time }
            guard let time, time > now else { return nil }
            return (update, time)
        }
        return Array(upcoming.sorted { $0.time < $1.time }.prefix(limit).map(\.update))
    }

    /// Stop sequences at which each trip visits a stop, in one query
    private func stopSequencesByTrip(at stopId: String) async throws -> [String: Set<Int>] {
        let stopTimes = try await scheduleService.fetchStopTimes(stopId: stopId)
        return stopTimes.reduce(into: [:]) { map, stopTime in
            map[stopTime.tripId, default: []].insert(stopTime.stopSequence)
        }
    }

    nonisolated static func isUpdate(
        _ stopUpdate: StopTimeUpdate,
        forStop stopId: String,
        tripId: String?,
        sequences: [String: Set<Int>]
    ) -> Bool {
        if stopUpdate.stopId == stopId {
            return true
        }
        guard let tripId, let sequence = stopUpdate.stopSequence else { return false }
        return sequences[tripId]?.contains(sequence) == true
    }

    // MARK: - Alerts

    /// Fetches all current service alerts
    /// - Returns: Array of alerts
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchAlerts() async throws -> [Alert] {
        let data = try await apiClient.fetch(from: .alerts)
        return try await parser.parseAlerts(data)
    }

    /// Fetches alerts filtered by route
    /// - Parameter routeId: The route ID to filter by
    /// - Returns: Array of alerts affecting the specified route
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchAlerts(routeId: String) async throws -> [Alert] {
        let alerts = try await fetchAlerts()
        return alerts.filter { alert in
            alert.affectsRoute(routeId)
        }
    }

    /// Fetches alerts filtered by stop
    /// - Parameter stopId: The stop ID to filter by
    /// - Returns: Array of alerts affecting the specified stop
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchAlerts(stopId: String) async throws -> [Alert] {
        let alerts = try await fetchAlerts()
        return alerts.filter { alert in
            alert.affectsStop(stopId)
        }
    }

    /// Fetches only currently active alerts
    /// - Returns: Array of active alerts
    /// - Throws: NetworkError or ParsingError if the request fails
    public func fetchActiveAlerts() async throws -> [Alert] {
        let alerts = try await fetchAlerts()
        return alerts.filter(\.isActive)
    }
}
