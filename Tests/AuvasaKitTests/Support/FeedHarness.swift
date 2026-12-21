import Foundation
import ZIPFoundation
@testable import AuvasaKit

/// Serves canned responses for the stub host, so a client can be tested end to end without the
/// AUVASA servers: static GTFS in an in-memory database, real-time feeds from here.
final class StubURLProtocol: URLProtocol {
    struct Response {
        let status: Int
        let body: Data
        var error: URLError.Code?
        var delay: TimeInterval = 0
    }

    static let host = "stub.auvasa.test"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: Response] = [:]
    nonisolated(unsafe) private static var requestCounts: [String: Int] = [:]

    static func set(_ path: String, status: Int = 200, body: Data = Data(), delay: TimeInterval = 0) {
        lock.withLock { responses[path] = Response(status: status, body: body, delay: delay) }
    }

    /// Fails requests to `path` as the network would, e.g. with `.notConnectedToInternet`
    static func fail(_ path: String, with code: URLError.Code) {
        lock.withLock { responses[path] = Response(status: 0, body: Data(), error: code) }
    }

    static func requests(to path: String) -> Int {
        lock.withLock { requestCounts[path] ?? 0 }
    }

    static func reset() {
        lock.withLock {
            responses = [:]
            requestCounts = [:]
        }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        let response = Self.lock.withLock {
            Self.requestCounts[path, default: 0] += 1
            return Self.responses[path]
        } ?? Response(status: 404, body: Data())
        if response.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + response.delay) { [weak self] in
                self?.respond(with: response, url: url)
            }
        } else {
            respond(with: response, url: url)
        }
    }

    private func respond(with response: Response, url: URL) {
        if let code = response.error {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: nil, headerFields: nil)
        if let http {
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

enum FeedHarness {
    static let tripUpdatesPath = "/tripupdate"
    static let vehiclesPath = "/vehicleposition"
    static let alertsPath = "/alert"

    private static func url(_ path: String) -> URL {
        URL(string: "http://\(StubURLProtocol.host)\(path)") ?? URL(fileURLWithPath: "/")
    }

    /// A client on its own in-memory database loaded with `gtfs`, reading feeds from the stub
    static func client(gtfs: GTFSFixture) async throws -> AuvasaClient {
        let database = DatabaseManager(inMemory: true)
        try await GTFSImporter(databaseManager: database).importGTFSData(zipData: gtfs.zip())

        let endpoints = APIEndpointConfiguration(
            vehiclePositionsURL: url(vehiclesPath),
            tripUpdatesURL: url(tripUpdatesPath),
            alertsURL: url(alertsPath),
            staticDataURL: url("/gtfs")
        )
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [StubURLProtocol.self]
        return AuvasaClient(
            configuration: .init(timeout: 5, databaseManager: database, endpointConfiguration: endpoints),
            sessionConfiguration: session
        )
    }
}

/// A small GTFS feed written as CSV and zipped the way AUVASA publishes it
struct GTFSFixture {
    struct TripSpec {
        let id: String
        let route: String
        var service = "WEEK"
        var headsign = "Centro"
        var direction = 0
        /// (stop, "HH:MM:SS"), in stop sequence order from 1
        let stops: [(String, String)]
    }

    var trips: [TripSpec]
    /// calendar_dates.txt rows: "service_id,date,exception_type"
    var calendarDates: [String] = []
    /// stops.txt rows: "stop_id,stop_code,stop_name,stop_lat,stop_lon"
    var stops = [
        "A,1,Plaza A,41.65,-4.72",
        "S,2,Parada S,41.651,-4.721",
        "B,3,Plaza B,41.652,-4.722",
        "C,4,Plaza C,41.653,-4.723"
    ]

    func zip() throws -> Data {
        let tripsCSV = ["trip_id,route_id,service_id,trip_headsign,direction_id"]
            + trips.map { "\($0.id),\($0.route),\($0.service),\($0.headsign),\($0.direction)" }
        let stopTimesCSV = ["trip_id,arrival_time,departure_time,stop_id,stop_sequence"]
            + trips.flatMap { trip in
                trip.stops.enumerated().map { index, stop in
                    "\(trip.id),\(stop.1),\(stop.1),\(stop.0),\(index + 1)"
                }
            }
        let files: [String: [String]] = [
            "stops.txt": ["stop_id,stop_code,stop_name,stop_lat,stop_lon"] + stops,
            "routes.txt": [
                "route_id,route_short_name,route_long_name,route_type",
                "R1,1,Línea 1,3",
                "R2,2,Línea 2,3"
            ],
            "trips.txt": tripsCSV,
            "stop_times.txt": stopTimesCSV,
            "calendar.txt": [
                "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date",
                "WEEK,1,1,1,1,1,1,1,20200101,20391231",
                "NEVER,0,0,0,0,0,0,0,20200101,20391231"
            ]
        ]
        var allFiles = files
        if !calendarDates.isEmpty {
            allFiles["calendar_dates.txt"] = ["service_id,date,exception_type"] + calendarDates
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gtfs_\(UUID().uuidString)")
        let zipURL = dir.appendingPathExtension("zip")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: zipURL)
        }
        for (name, lines) in allFiles {
            try lines.joined(separator: "\n").write(
                to: dir.appendingPathComponent(name),
                atomically: true,
                encoding: .utf8
            )
        }
        try FileManager.default.zipItem(at: dir, to: zipURL, shouldKeepParent: false)
        return try Data(contentsOf: zipURL)
    }
}

/// GTFS-Realtime feeds built with the generated protobuf types
enum RealtimeFeed {
    struct StopUpdate {
        var sequence: Int?
        var stopId: String?
        var delay: Int32?
        var time: Date?
        var skipped = false
    }

    struct Update {
        let tripId: String
        var routeId: String?
        var startTime: String?
        var startDate: String?
        var canceled = false
        var delay: Int32?
        var vehicleId: String?
        var stops: [StopUpdate] = []
    }

    struct Vehicle {
        let id: String
        var tripId: String?
        var routeId: String?
        var startTime: String?
        var currentStopSequence: UInt32?
        var timestamp = Date()
    }

    static func tripUpdates(_ updates: [Update], generatedAt: Date = Date()) throws -> Data {
        var feed = header(generatedAt)
        feed.entity = updates.map { update in
            var entity = TransitRealtime_FeedEntity()
            entity.id = update.tripId
            var tripUpdate = TransitRealtime_TripUpdate()
            tripUpdate.trip = descriptor(
                tripId: update.tripId,
                routeId: update.routeId,
                startTime: update.startTime,
                startDate: update.startDate
            )
            if update.canceled {
                tripUpdate.trip.scheduleRelationship = .canceled
            }
            if let delay = update.delay {
                tripUpdate.delay = delay
            }
            if let vehicleId = update.vehicleId {
                tripUpdate.vehicle.id = vehicleId
            }
            tripUpdate.stopTimeUpdate = update.stops.map { stop in
                var stopUpdate = TransitRealtime_TripUpdate.StopTimeUpdate()
                if let sequence = stop.sequence {
                    stopUpdate.stopSequence = UInt32(sequence)
                }
                if let stopId = stop.stopId {
                    stopUpdate.stopID = stopId
                }
                if stop.skipped {
                    stopUpdate.scheduleRelationship = .skipped
                }
                var event = TransitRealtime_TripUpdate.StopTimeEvent()
                if let delay = stop.delay {
                    event.delay = delay
                }
                if let time = stop.time {
                    event.time = Int64(time.timeIntervalSince1970)
                }
                if stop.delay != nil || stop.time != nil {
                    stopUpdate.departure = event
                }
                return stopUpdate
            }
            entity.tripUpdate = tripUpdate
            return entity
        }
        return try feed.serializedData()
    }

    static func vehicles(_ vehicles: [Vehicle], generatedAt: Date = Date()) throws -> Data {
        var feed = header(generatedAt)
        feed.entity = vehicles.map { vehicle in
            var entity = TransitRealtime_FeedEntity()
            entity.id = vehicle.id
            var position = TransitRealtime_VehiclePosition()
            position.vehicle.id = vehicle.id
            position.position.latitude = 41.65
            position.position.longitude = -4.72
            position.timestamp = UInt64(vehicle.timestamp.timeIntervalSince1970)
            if vehicle.tripId != nil || vehicle.routeId != nil {
                position.trip = descriptor(
                    tripId: vehicle.tripId,
                    routeId: vehicle.routeId,
                    startTime: vehicle.startTime,
                    startDate: nil
                )
            }
            if let sequence = vehicle.currentStopSequence {
                position.currentStopSequence = sequence
            }
            entity.vehicle = position
            return entity
        }
        return try feed.serializedData()
    }

    private static func header(_ generatedAt: Date) -> TransitRealtime_FeedMessage {
        var feed = TransitRealtime_FeedMessage()
        feed.header.gtfsRealtimeVersion = "2.0"
        feed.header.timestamp = UInt64(generatedAt.timeIntervalSince1970)
        return feed
    }

    private static func descriptor(
        tripId: String?,
        routeId: String?,
        startTime: String?,
        startDate: String?
    ) -> TransitRealtime_TripDescriptor {
        var trip = TransitRealtime_TripDescriptor()
        if let tripId {
            trip.tripID = tripId
        }
        if let routeId {
            trip.routeID = routeId
        }
        if let startTime {
            trip.startTime = startTime
        }
        if let startDate {
            trip.startDate = startDate
        }
        return trip
    }
}
