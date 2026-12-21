import Foundation

// MARK: - Journey Planning

extension AuvasaClient {
    /// Plans journeys by bus between two places, on the device, from the static timetable (and
    /// real-time estimates for journeys starting soon).
    ///
    /// Returns the journeys that are best for their number of transfers: the fastest one, and any
    /// with fewer transfers that is still worth taking, plus walking all the way when it is close.
    /// With `.departAt` they are sorted by arrival; with `.arriveBy`, latest departure first.
    ///
    /// - Parameters:
    ///   - origin: Where the journey starts
    ///   - destination: Where it ends
    ///   - time: When to leave, or when to arrive
    ///   - options: Walking limits, transfers and search window
    /// - Returns: Journeys, best first; empty when no bus connects the two places in the window
    ///
    /// Example:
    /// ```swift
    /// let journeys = try await client.planJourney(
    ///     from: Coordinate(latitude: 41.6520, longitude: -4.7286),
    ///     to: Coordinate(latitude: 41.6327, longitude: -4.7556),
    ///     time: .departAt(Date())
    /// )
    /// for leg in journeys.first?.legs ?? [] { print(leg) }
    /// ```
    public func planJourney(
        from origin: Coordinate,
        to destination: Coordinate,
        time: JourneyTime,
        options: JourneyOptions = .default
    ) async throws -> [Journey] {
        try await planJourney(from: origin, to: destination, time: time, options: options, now: Date())
    }

    func planJourney(
        from origin: Coordinate,
        to destination: Coordinate,
        time: JourneyTime,
        options: JourneyOptions,
        now: Date
    ) async throws -> [Journey] {
        var journeys: [Journey] = []
        var searchTime = time
        for _ in 0..<max(1, options.alternatives) {
            let found = try await searchJourneys(
                from: origin, to: destination, time: searchTime, options: options, now: now
            )
            guard let best = Self.ordered(found, for: searchTime).first else { break }
            journeys += found
            // The next search starts just after this one's bus leaves, or arrives just before it
            searchTime = switch time {
            case .departAt: .departAt(best.rides.first?.departure.addingTimeInterval(1) ?? best.departure)
            case .arriveBy: .arriveBy(best.rides.last?.arrival.addingTimeInterval(-1) ?? best.arrival)
            }
        }
        if let walk = Self.walkOnly(from: origin, to: destination, time: time, options: options) {
            journeys.append(walk)
        }
        return Self.ordered(Self.worthTaking(journeys), for: time)
    }

    /// A transfer is only worth offering if it gets you there this much sooner
    static let transferWorth: TimeInterval = 3 * 60

    /// Drops journeys another one beats, at the minute people read: leaving no sooner, arriving no
    /// later and changing buses no more often (e.g. an earlier bus that only waits longer for the
    /// same connection), or one with fewer transfers that is nearly as good
    static func worthTaking(_ journeys: [Journey]) -> [Journey] {
        func minute(_ date: Date) -> Int {
            Int((date.timeIntervalSince1970 / 60).rounded(.down))
        }
        func beats(_ other: Journey, _ journey: Journey) -> Bool {
            let leavesNoSooner = minute(other.departure) >= minute(journey.departure)
            let arrivesNoLater = minute(other.arrival) <= minute(journey.arrival)
            if other.transfers < journey.transfers {
                return leavesNoSooner
                    && other.arrival < journey.arrival.addingTimeInterval(transferWorth)
            }
            return other.transfers == journey.transfers && leavesNoSooner && arrivesNoLater
                && (minute(other.departure), -minute(other.arrival), -other.walkingDistance)
                > (minute(journey.departure), -minute(journey.arrival), -journey.walkingDistance)
        }
        return journeys.filter { journey in
            !journeys.contains { beats($0, journey) }
        }
    }

    /// One search: the journeys best for their number of transfers at `time`
    private func searchJourneys(
        from origin: Coordinate,
        to destination: Coordinate,
        time: JourneyTime,
        options: JourneyOptions,
        now: Date
    ) async throws -> [Journey] {
        let stops = try await plannerTimetable.stops()
        let footpaths = try await plannerTimetable.footpaths(
            maxDistance: options.maxTransferWalkDistance,
            walkingSpeed: options.walkingSpeed
        )

        let window: ClosedRange<Date> = switch time {
        case .departAt(let date): date...date.addingTimeInterval(options.searchWindow)
        case .arriveBy(let date): date.addingTimeInterval(-options.searchWindow)...date
        }
        var runs = try await plannerRuns(in: window)
        if options.useRealtime, window.lowerBound <= now.addingTimeInterval(30 * 60), window.upperBound >= now {
            await applyRealtime(to: &runs, stops: stops)
        }

        let connections = Self.connections(of: runs, in: window)
        let nearOrigin = Self.stopsWithinWalk(of: origin, stops: stops, options: options)
        let nearDestination = Self.stopsWithinWalk(of: destination, stops: stops, options: options)

        var scan = ConnectionScan(
            stopCount: stops.count,
            footpaths: footpaths,
            maxRides: options.maxTransfers + 1,
            transferSlack: Int(options.minTransferTime)
        )

        let (paths, isForward) = Self.searchPaths(
            scan: &scan,
            time: time,
            window: window,
            connections: connections,
            runs: runs,
            ends: (nearOrigin, nearDestination)
        )

        var lookup = JourneyLookup(stops: stops, routeService: routeService, walkingSpeed: options.walkingSpeed)
        var journeys: [Journey] = []
        for path in paths {
            let parts = Self.parts(of: path, forward: isForward)
            try await journeys.append(Self.journey(
                parts: parts, origin: origin, destination: destination, runs: runs, lookup: &lookup
            ))
        }
        return journeys
    }

    /// Runs the scan and returns each result's steps from the origin side, and whether the search
    /// ran forwards in time
    private static func searchPaths(
        scan: inout ConnectionScan,
        time: JourneyTime,
        window: ClosedRange<Date>,
        connections: [PlannerConnection],
        runs: [PlannerRun],
        ends: (origin: [(stop: Int, seconds: Int)], destination: [(stop: Int, seconds: Int)])
    ) -> (paths: [[(stop: Int, step: ConnectionScan.Step)]], isForward: Bool) {
        switch time {
        case .departAt(let date):
            let results = scan.run(
                connections: connections,
                runCount: runs.count,
                startTime: Int(date.timeIntervalSince1970),
                sources: ends.origin,
                targets: ends.destination,
                latestDeparture: Int(window.upperBound.timeIntervalSince1970)
            )
            return (results.map { scan.path(to: $0.stop, rides: $0.rides, runs: runs) }, true)

        case .arriveBy(let date):
            // Searching back from the arrival is a forward search over the reversed timetable,
            // whose paths read backwards run from the origin side
            let results = scan.run(
                connections: connections.map(\.reversed).sorted { $0.departure < $1.departure },
                runCount: runs.count,
                startTime: -Int(date.timeIntervalSince1970),
                sources: ends.destination,
                targets: ends.origin,
                latestDeparture: -Int(window.lowerBound.timeIntervalSince1970)
            )
            return (results.map { Array(scan.path(to: $0.stop, rides: $0.rides, runs: runs).reversed()) }, false)
        }
    }

    // MARK: - Timetable

    /// Every run of the service days that can be on the road in the window
    private func plannerRuns(in window: ClosedRange<Date>) async throws -> [PlannerRun] {
        let start = Int(window.lowerBound.timeIntervalSince1970)
        let end = Int(window.upperBound.timeIntervalSince1970)
        let firstDay = TransitClock.serviceDay(containing: window.lowerBound)
        let lastDay = TransitClock.serviceDay(containing: window.upperBound)
        var days: [Date] = []
        var day = TransitClock.calendar.date(byAdding: .day, value: -1, to: firstDay) ?? firstDay
        while day <= lastDay {
            days.append(day)
            day = TransitClock.calendar.date(byAdding: .day, value: 1, to: day) ?? lastDay.addingTimeInterval(1)
        }

        var runs: [PlannerRun] = []
        for serviceDay in days {
            let services = try await scheduleService.activeServiceIds(onServiceDay: serviceDay)
            guard !services.isEmpty else { continue }
            let reference = Int(TransitClock.referenceTime(of: serviceDay).timeIntervalSince1970)
            for scheduled in try await plannerTimetable.trips(services: services) {
                guard
                    let first = scheduled.visits.first, let last = scheduled.visits.last,
                    reference + first.departure <= end, reference + last.arrival >= start else { continue }
                runs.append(PlannerRun(
                    trip: scheduled.trip,
                    serviceDay: serviceDay,
                    visits: scheduled.visits.map { visit in
                        PlannerRun.Visit(
                            stop: visit.stop,
                            arrival: reference + visit.arrival,
                            departure: reference + visit.departure,
                            sequence: visit.sequence,
                            canBoard: visit.canBoard,
                            canAlight: visit.canAlight
                        )
                    }
                ))
            }
        }
        return runs
    }

    /// Moves runs to their real-time estimates: canceled runs lose their stops, skipped stops
    /// can't be used, delays shift the times. A failing feed leaves the timetable.
    private func applyRealtime(to runs: inout [PlannerRun], stops: [Stop]) async {
        let (updates, status) = await tripUpdatesForArrivals()
        guard status.isAvailable, !updates.isEmpty else { return }

        for index in runs.indices {
            runs[index] = realtimeRun(runs[index], updates: updates, stops: stops)
        }
    }

    /// A run moved to its real-time estimates, when the feed has an update for it
    private func realtimeRun(_ run: PlannerRun, updates: [TripUpdate], stops: [Stop]) -> PlannerRun {
        let stopTimes = run.visits.map { visit in
            StopTime(
                tripId: run.trip.id,
                arrivalTime: Self.gtfsTime(visit.arrival, serviceDay: run.serviceDay),
                departureTime: Self.gtfsTime(visit.departure, serviceDay: run.serviceDay),
                stopId: stops[visit.stop].id,
                stopSequence: visit.sequence
            )
        }
        guard
            let firstDeparture = stopTimes.first?.departureTime,
            let update = findMatchingTripUpdate(
                for: run.trip,
                firstDepartureTime: firstDeparture,
                serviceDate: TransitClock.serviceDateString(run.serviceDay),
                in: updates
            ) else { return run }

        var updated = run
        updated.isRealtime = update.trip.scheduleRelationship != .canceled
        for (position, stopTime) in stopTimes.enumerated() {
            let visit = run.visits[position]
            let estimate: RealtimeEstimate = update.trip.scheduleRelationship == .canceled
                ? .canceled
                : realtimeEstimate(
                    for: stopTime,
                    scheduledDate: Date(timeIntervalSince1970: TimeInterval(visit.departure)),
                    tripStopTimes: stopTimes,
                    serviceDay: run.serviceDay,
                    update: update
                )
            switch estimate {
            case .estimate(_, let delay):
                updated.visits[position].arrival = visit.arrival + delay
                updated.visits[position].departure = visit.departure + delay
            case .skipped, .canceled:
                updated.visits[position].canBoard = false
                updated.visits[position].canAlight = false
            case .none, .passed:
                break
            }
        }
        return updated
    }

    private static func gtfsTime(_ seconds: Int, serviceDay: Date) -> String {
        TransitClock.gtfsTime(of: Date(timeIntervalSince1970: TimeInterval(seconds)), serviceDay: serviceDay)
    }

    /// Each hop between consecutive stops of a run, departing in the window, earliest first
    static func connections(of runs: [PlannerRun], in window: ClosedRange<Date>) -> [PlannerConnection] {
        let start = Int(window.lowerBound.timeIntervalSince1970)
        let end = Int(window.upperBound.timeIntervalSince1970)
        var connections: [PlannerConnection] = []
        for (runIndex, run) in runs.enumerated() {
            for position in run.visits.indices.dropLast() {
                let from = run.visits[position]
                let to = run.visits[position + 1]
                // Delays can make times run backwards between stops; never let a hop go back
                let arrival = max(to.arrival, from.departure)
                guard from.departure <= end, arrival >= start else { continue }
                connections.append(PlannerConnection(
                    departure: from.departure,
                    arrival: arrival,
                    fromStop: from.stop,
                    toStop: to.stop,
                    run: runIndex,
                    fromPosition: position,
                    toPosition: position + 1,
                    canBoard: from.canBoard,
                    canAlight: to.canAlight
                ))
            }
        }
        return connections.sorted { ($0.departure, $0.arrival) < ($1.departure, $1.arrival) }
    }

    /// Stops within walking distance of a place, with the seconds to walk there
    static func stopsWithinWalk(
        of place: Coordinate,
        stops: [Stop],
        options: JourneyOptions
    ) -> [(stop: Int, seconds: Int)] {
        stops.enumerated().compactMap { index, stop in
            let distance = PlannerTimetable.walkingDistance(place, stop.coordinate)
            guard distance <= options.maxWalkDistance else { return nil }
            return (index, Int((distance / options.walkingSpeed).rounded(.up)))
        }
    }

    // MARK: - Journeys

    private static func walkOnly(
        from origin: Coordinate,
        to destination: Coordinate,
        time: JourneyTime,
        options: JourneyOptions
    ) -> Journey? {
        let distance = PlannerTimetable.walkingDistance(origin, destination)
        guard distance <= options.maxWalkOnlyDistance else { return nil }
        let duration = distance / options.walkingSpeed
        let (departure, arrival) = switch time {
        case .departAt(let date): (date, date.addingTimeInterval(duration))
        case .arriveBy(let date): (date.addingTimeInterval(-duration), date)
        }
        let walk = JourneyWalk(
            from: .coordinate(origin),
            to: .coordinate(destination),
            distance: distance,
            departure: departure,
            arrival: arrival
        )
        return Journey(legs: [.walk(walk)])
    }

    /// Soonest arrival first when leaving at a time; latest departure first when arriving by one.
    /// Ties go to fewer transfers, then less walking.
    static func ordered(_ journeys: [Journey], for time: JourneyTime) -> [Journey] {
        var seen = Set<String>()
        let unique = journeys.filter { seen.insert($0.id).inserted }
        return unique.sorted { first, second in
            switch time {
            case .departAt:
                if first.arrival != second.arrival {
                    return first.arrival < second.arrival
                }
            case .arriveBy:
                if first.departure != second.departure {
                    return first.departure > second.departure
                }
            }
            if first.transfers != second.transfers {
                return first.transfers < second.transfers
            }
            return first.walkingDistance < second.walkingDistance
        }
    }

    /// A path's parts, origin first. In a forward search each step says how its stop was reached
    /// coming from the origin; in a backward one, how it was reached coming from the destination.
    private static func parts(
        of steps: [(stop: Int, step: ConnectionScan.Step)],
        forward: Bool
    ) -> [JourneyPart] {
        var parts: [JourneyPart] = []
        if !forward, let first = steps.first?.stop {
            parts.append(.walk([.origin, .stop(first)]))
        }
        for step in steps {
            switch step.step {
            case .start:
                parts.append(.walk(forward ? [.origin, .stop(step.stop)] : [.stop(step.stop), .destination]))
            case .ride(let run, let from, let to):
                parts.append(.ride(run: run, board: min(from, to), alight: max(from, to)))
            case .walk(let fromStop):
                parts.append(.walk(forward ? [.stop(fromStop), .stop(step.stop)] : [.stop(step.stop), .stop(fromStop)]))
            }
        }
        if forward, let last = steps.last?.stop {
            parts.append(.walk([.stop(last), .destination]))
        }
        return parts
    }

    /// A step of a journey before its times are set
    private enum JourneyPart {
        enum End {
            case origin
            case destination
            case stop(Int)
        }

        /// The places walked through, first to last
        case walk([End])
        case ride(run: Int, board: Int, alight: Int)
    }

    /// Joins a walk to a stop followed by a walk on from it into one walk through that stop
    private static func merged(_ parts: [JourneyPart]) -> [JourneyPart] {
        var result: [JourneyPart] = []
        for part in parts {
            if case .walk(let previous) = result.last, case .walk(let next) = part {
                result[result.count - 1] = .walk(previous + next.dropFirst())
            } else {
                result.append(part)
            }
        }
        return result
    }

    /// Turns parts into legs. Rides keep their times; a walk ends when the next ride leaves or
    /// starts when the previous one arrives.
    private static func journey(
        parts: [JourneyPart],
        origin: Coordinate,
        destination: Coordinate,
        runs: [PlannerRun],
        lookup: inout JourneyLookup
    ) async throws -> Journey {
        func place(_ end: JourneyPart.End) -> JourneyPlace {
            switch end {
            case .origin: .coordinate(origin)
            case .destination: .coordinate(destination)
            case .stop(let index): .stop(lookup.stops[index])
            }
        }

        var legs: [JourneyLeg] = []
        let parts = merged(parts)
        for (index, part) in parts.enumerated() {
            switch part {
            case .ride(let runIndex, let board, let alight):
                let run = runs[runIndex]
                let route = try await lookup.route(id: run.trip.routeId)
                legs.append(.ride(JourneyRide(
                    route: route,
                    trip: run.trip,
                    from: lookup.stops[run.visits[board].stop],
                    to: lookup.stops[run.visits[alight].stop],
                    departure: Date(timeIntervalSince1970: TimeInterval(run.visits[board].departure)),
                    arrival: Date(timeIntervalSince1970: TimeInterval(run.visits[alight].arrival)),
                    intermediateStops: run.visits[(board + 1)..<alight].map { lookup.stops[$0.stop] },
                    isRealtime: run.isRealtime
                )))

            case .walk(let ends):
                let places = ends.map(place)
                guard let from = places.first, let to = places.last else { continue }
                let distance = zip(places, places.dropFirst()).reduce(0) { total, hop in
                    total + PlannerTimetable.walkingDistance(hop.0.coordinate, hop.1.coordinate)
                }
                guard distance > 0 else { continue }
                let duration = distance / lookup.walkingSpeed
                let previousArrival = legs.last?.arrival
                let nextDeparture = parts[(index + 1)...].lazy.compactMap { part -> Date? in
                    guard case .ride(let runIndex, let board, _) = part else { return nil }
                    return Date(timeIntervalSince1970: TimeInterval(runs[runIndex].visits[board].departure))
                }.first
                let departure = previousArrival ?? nextDeparture.map { $0.addingTimeInterval(-duration) } ?? Date()
                legs.append(.walk(JourneyWalk(
                    from: from,
                    to: to,
                    distance: distance,
                    departure: departure,
                    arrival: departure.addingTimeInterval(duration)
                )))
            }
        }
        return Journey(legs: legs)
    }
}

/// Stops and routes for building journeys, with routes cached across a search
struct JourneyLookup {
    let stops: [Stop]
    let routeService: RouteService
    let walkingSpeed: Double
    private var routes: [String: Route] = [:]

    init(stops: [Stop], routeService: RouteService, walkingSpeed: Double) {
        self.stops = stops
        self.routeService = routeService
        self.walkingSpeed = walkingSpeed
    }

    mutating func route(id: String) async throws -> Route {
        if let route = routes[id] {
            return route
        }
        let route = try await routeService.fetchRoute(id: id) ?? Route(id: id, shortName: id, longName: "", type: .bus)
        routes[id] = route
        return route
    }
}
