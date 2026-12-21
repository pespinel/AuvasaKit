import CoreData
import Foundation

/// The static timetable in the shape the journey planner scans: stops by index, and each service's
/// trips with their stop times in seconds. Loaded from the database once per service and kept until
/// the static data changes.
actor PlannerTimetable {
    struct Visit: Sendable {
        let stop: Int
        /// Seconds from the service day's reference time (noon minus 12 h)
        let arrival: Int
        let departure: Int
        let sequence: Int
        let canBoard: Bool
        let canAlight: Bool
    }

    struct ScheduledTrip: Sendable {
        let trip: Trip
        let visits: [Visit]
    }

    private let databaseManager: DatabaseManager
    private let stopService: StopService
    private var loadedStops: [Stop]?
    private var stopIndex: [String: Int] = [:]
    private var tripsByService: [String: [ScheduledTrip]] = [:]
    private var footpathCache: (distance: Double, speed: Double, paths: [[(stop: Int, seconds: Int)]])?

    init(databaseManager: DatabaseManager, stopService: StopService) {
        self.databaseManager = databaseManager
        self.stopService = stopService
    }

    /// Forgets everything, after new static data is imported
    func invalidate() {
        loadedStops = nil
        stopIndex = [:]
        tripsByService = [:]
        footpathCache = nil
    }

    func stops() async throws -> [Stop] {
        if let loadedStops {
            return loadedStops
        }
        let stops = try await stopService.fetchAllStops().sorted { $0.id < $1.id }
        loadedStops = stops
        stopIndex = Dictionary(stops.enumerated().map { ($1.id, $0) }) { first, _ in first }
        return stops
    }

    /// Walking links between stops up to `maxDistance` metres apart
    func footpaths(maxDistance: Double, walkingSpeed: Double) async throws -> [[(stop: Int, seconds: Int)]] {
        if let footpathCache, footpathCache.distance == maxDistance, footpathCache.speed == walkingSpeed {
            return footpathCache.paths
        }
        let stops = try await stops()
        var paths = Array(repeating: [(stop: Int, seconds: Int)](), count: stops.count)
        for first in stops.indices {
            for second in stops.indices where second > first {
                let distance = Self.walkingDistance(stops[first].coordinate, stops[second].coordinate)
                guard distance <= maxDistance else { continue }
                let seconds = Int((distance / walkingSpeed).rounded(.up))
                paths[first].append((second, seconds))
                paths[second].append((first, seconds))
            }
        }
        footpathCache = (maxDistance, walkingSpeed, paths)
        return paths
    }

    /// Straight-line distance made longer for streets, which rarely go straight
    static func walkingDistance(_ from: Coordinate, _ to: Coordinate) -> Double {
        from.distance(to: to) * 1.25
    }

    /// The trips of the given services with their stop times
    func trips(services: Set<String>) async throws -> [ScheduledTrip] {
        _ = try await stops()
        let missing = services.subtracting(tripsByService.keys)
        if !missing.isEmpty {
            let loaded = try await loadTrips(services: missing)
            for service in missing {
                tripsByService[service] = loaded[service] ?? []
            }
        }
        return services.flatMap { tripsByService[$0] ?? [] }
    }

    private func loadTrips(services: Set<String>) async throws -> [String: [ScheduledTrip]] {
        let stopIndex = stopIndex
        let context = await databaseManager.newBackgroundContext()
        return try await context.perform {
            let trips = try Self.fetchTrips(services: services, in: context)
            guard !trips.isEmpty else { return [:] }
            let visitsByTrip = try Self.fetchVisits(tripIds: trips.map(\.id), stopIndex: stopIndex, in: context)

            var byService = [String: [ScheduledTrip]]()
            for trip in trips {
                guard let visits = visitsByTrip[trip.id], visits.count > 1 else { continue }
                byService[trip.serviceId, default: []].append(
                    ScheduledTrip(trip: trip, visits: visits.sorted { $0.sequence < $1.sequence })
                )
            }
            return byService
        }
    }

    nonisolated private static func fetchTrips(
        services: Set<String>,
        in context: NSManagedObjectContext
    ) throws -> [Trip] {
        let request = NSFetchRequest<GTFSTrip>(entityName: "GTFSTrip")
        request.predicate = NSPredicate(format: "serviceId IN %@", services)
        return try context.fetch(request).map { gtfsTrip in
            Trip(
                id: gtfsTrip.id,
                routeId: gtfsTrip.routeId,
                serviceId: gtfsTrip.serviceId,
                headsign: gtfsTrip.headsign,
                shortName: gtfsTrip.shortName,
                directionId: Int(gtfsTrip.directionId),
                blockId: gtfsTrip.blockId,
                shapeId: gtfsTrip.shapeId,
                wheelchairAccessible: WheelchairAccessibility(rawValue: Int(gtfsTrip.wheelchairAccessible))
                    ?? .unknown,
                bikesAllowed: BikesAllowed(rawValue: Int(gtfsTrip.bikesAllowed)) ?? .unknown
            )
        }
    }

    /// Stop times of the trips as visits, read as plain values for speed
    nonisolated private static func fetchVisits(
        tripIds: [String],
        stopIndex: [String: Int],
        in context: NSManagedObjectContext
    ) throws -> [String: [Visit]] {
        let request = NSFetchRequest<NSDictionary>(entityName: "GTFSStopTime")
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = [
            "tripId", "stopId", "arrivalTime", "departureTime", "stopSequence", "pickupType", "dropOffType"
        ]
        request.predicate = NSPredicate(format: "tripId IN %@", tripIds)
        var visitsByTrip = [String: [Visit]]()
        for row in try context.fetch(request) {
            guard
                let tripId = row["tripId"] as? String,
                let stopId = row["stopId"] as? String,
                let stop = stopIndex[stopId],
                let departure = (row["departureTime"] as? String).flatMap(seconds),
                let sequence = row["stopSequence"] as? Int else { continue }
            visitsByTrip[tripId, default: []].append(Visit(
                stop: stop,
                arrival: (row["arrivalTime"] as? String).flatMap(seconds) ?? departure,
                departure: departure,
                sequence: sequence,
                // GTFS pickup/drop-off type 1 means none at this stop
                canBoard: (row["pickupType"] as? Int) != 1,
                canAlight: (row["dropOffType"] as? Int) != 1
            ))
        }
        return visitsByTrip
    }

    /// Seconds in a GTFS time "HH:MM:SS" (hours may pass 24)
    nonisolated static func seconds(_ gtfsTime: String) -> Int? {
        let parts = gtfsTime.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3_600 + parts[1] * 60 + parts[2]
    }
}
