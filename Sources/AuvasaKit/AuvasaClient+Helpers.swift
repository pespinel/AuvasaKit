import Foundation

/// What the real-time feed says about one scheduled visit of a trip to a stop
enum RealtimeEstimate: Equatable {
    /// No usable real-time information: show the scheduled time
    case none
    /// The trip will not stop here (SKIPPED)
    case skipped
    /// The whole trip is canceled
    case canceled
    /// The bus is already past this stop: the feed only has updates for later stops
    case passed
    /// Estimated time and delay in seconds against the schedule
    case estimate(time: Date, delay: Int)
}

// MARK: - Arrival Helpers

extension AuvasaClient {
    /// How far back scheduled departures are read, so a late bus stays listed after its scheduled
    /// time until its estimate passes
    static let lateBusLookBehind: TimeInterval = 60 * 60

    /// How long an arrival stays listed after its best time
    static let passedArrivalGrace: TimeInterval = 30

    /// Finds the trip update for a scheduled trip run on a service date
    /// 1. Exact tripId match
    /// 2. routeId + startTime (+ directionId), for feeds whose trip IDs differ from the static GTFS
    ///
    /// Either way the update must not name another service date or direction. Returns nil rather
    /// than guessing: another trip of the same route is a different bus, and borrowing its times
    /// shows wrong arrivals (e.g. an hour early).
    nonisolated func findMatchingTripUpdate(
        for trip: Trip,
        firstDepartureTime: String,
        serviceDate: String? = nil,
        in updates: [TripUpdate]
    ) -> TripUpdate? {
        func sameRun(_ update: TripUpdate) -> Bool {
            if let serviceDate, let startDate = update.trip.startDate, startDate != serviceDate {
                return false
            }
            if
                let direction = update.trip.directionId, let tripDirection = trip.directionId,
                direction != tripDirection
            {
                return false
            }
            return true
        }

        if let exactMatch = updates.first(where: { $0.trip.tripId == trip.id && sameRun($0) }) {
            return exactMatch
        }
        return updates.first { update in
            update.trip.routeId == trip.routeId && update.trip.startTime == firstDepartureTime && sameRun(update)
        }
    }

    /// Real-time estimate for a scheduled visit, following the GTFS-RT rules:
    /// - the update for this stop sequence wins (stopId only when the feed gives no sequence, as a
    ///   loop line visits the same stop twice);
    /// - otherwise the delay of the last earlier stop carries forward (NO_DATA stops it);
    /// - updates only for later stops mean the bus has passed this one;
    /// - otherwise a trip-level delay applies.
    nonisolated func realtimeEstimate(
        for stopTime: StopTime,
        scheduledDate: Date,
        tripStopTimes: [StopTime],
        serviceDay: Date,
        update: TripUpdate?
    ) -> RealtimeEstimate {
        guard let update else { return .none }

        func sequence(of stopUpdate: StopTimeUpdate) -> Int? {
            if let sequence = stopUpdate.stopSequence {
                return sequence
            }
            guard let stopId = stopUpdate.stopId else { return nil }
            return tripStopTimes.first { $0.stopId == stopId }?.stopSequence
        }

        let updates = update.stopTimeUpdates
            .compactMap { stopUpdate in sequence(of: stopUpdate).map { (sequence: $0, update: stopUpdate) } }
            .sorted { $0.sequence < $1.sequence }
        let target = stopTime.stopSequence

        if let own = updates.last(where: { $0.sequence == target })?.update {
            switch own.scheduleRelationship {
            case .skipped: return .skipped
            case .noData: return .none
            case .scheduled: break
            }
            if let delay = Self.delay(of: own, scheduledDate: scheduledDate) {
                return .estimate(time: scheduledDate.addingTimeInterval(TimeInterval(delay)), delay: delay)
            }
        }

        if let previous = updates.last(where: { $0.sequence < target && $0.update.scheduleRelationship != .skipped }) {
            if previous.update.scheduleRelationship == .noData {
                return .none
            }
            if
                let previousStop = tripStopTimes.first(where: { $0.stopSequence == previous.sequence }),
                let previousScheduled = TransitClock.date(
                    gtfsTime: previous.update.departure != nil ? previousStop.departureTime : previousStop.arrivalTime,
                    serviceDay: serviceDay
                ),
                let delay = Self.delay(of: previous.update, scheduledDate: previousScheduled)
            {
                return .estimate(time: scheduledDate.addingTimeInterval(TimeInterval(delay)), delay: delay)
            }
        }

        if let first = updates.first, first.sequence > target {
            return .passed
        }

        if let delay = update.delay {
            return .estimate(time: scheduledDate.addingTimeInterval(TimeInterval(delay)), delay: delay)
        }
        return .none
    }

    /// Delay in seconds a stop time update gives against a scheduled time: the explicit delay, or
    /// the estimated time minus the schedule
    nonisolated static func delay(of stopUpdate: StopTimeUpdate, scheduledDate: Date) -> Int? {
        guard let event = stopUpdate.departure ?? stopUpdate.arrival else { return nil }
        if let delay = event.delay {
            return delay
        }
        return event.time.map { Int($0.timeIntervalSince(scheduledDate).rounded()) }
    }

    /// A scheduled visit of a trip to a stop on one service day
    struct ScheduledVisit {
        let stopTime: StopTime
        let serviceDay: Date
    }

    /// Arrivals at a stop around `now`, from today's and (after midnight) yesterday's service,
    /// combined with real-time when the feed is available
    func buildStopArrivals(stopId: String, limit: Int, now: Date) async throws -> StopArrivals {
        let (updates, realtime) = await tripUpdatesForArrivals()
        // Departures already due are only worth reading when real-time can show them running late
        let visits = try await scheduledVisits(stopId: stopId, limit: limit, now: now, includeRecent: !updates.isEmpty)
        var lookup = StaticLookup(scheduleService: scheduleService, routeService: routeService)

        var arrivals: [Arrival] = []
        for visit in visits {
            if let arrival = try await arrival(stopId: stopId, visit: visit, updates: updates, lookup: &lookup) {
                arrivals.append(arrival)
            }
        }

        let upcoming = arrivals.filter { $0.bestTime >= now.addingTimeInterval(-Self.passedArrivalGrace) }
        return StopArrivals(arrivals: Array(Self.deduplicated(upcoming).prefix(limit)), realtime: realtime)
    }

    /// Scheduled visits to a stop: the next ones from `now`, and with `includeRecent` those due in the
    /// last hour, which a late bus has not made yet
    func scheduledVisits(stopId: String, limit: Int, now: Date, includeRecent: Bool) async throws -> [ScheduledVisit] {
        var visits: [ScheduledVisit] = []
        for serviceDay in TransitClock.activeServiceDays(at: now) {
            let nowTime = TransitClock.gtfsTime(of: now, serviceDay: serviceDay)
            if includeRecent {
                let recent = try await scheduleService.fetchDepartures(
                    stopId: stopId,
                    serviceDay: serviceDay,
                    fromTime: TransitClock.gtfsTime(
                        of: now.addingTimeInterval(-Self.lateBusLookBehind),
                        serviceDay: serviceDay
                    ),
                    beforeTime: nowTime,
                    limit: 100
                )
                visits += recent.map { ScheduledVisit(stopTime: $0, serviceDay: serviceDay) }
            }
            let next = try await scheduleService.fetchDepartures(
                stopId: stopId,
                serviceDay: serviceDay,
                fromTime: nowTime,
                limit: limit * 2
            )
            visits += next.map { ScheduledVisit(stopTime: $0, serviceDay: serviceDay) }
        }
        return visits
    }

    /// The arrival for a scheduled visit with its real-time estimate, or nil when the trip is
    /// canceled, the stop skipped or the bus already past
    func arrival(
        stopId: String,
        visit: ScheduledVisit,
        updates: [TripUpdate],
        lookup: inout StaticLookup
    ) async throws -> Arrival? {
        let departure = visit.stopTime.departureTime
        guard
            let trip = try await lookup.trip(id: visit.stopTime.tripId),
            let route = try await lookup.route(id: trip.routeId),
            let scheduledDate = TransitClock.date(gtfsTime: departure, serviceDay: visit.serviceDay) else
        {
            return nil
        }

        let estimate = try await realtimeEstimate(
            for: visit,
            trip: trip,
            scheduledDate: scheduledDate,
            updates: updates,
            lookup: &lookup
        )
        let estimatedTime: Date?
        let delay: Int?
        switch estimate {
        case .skipped, .passed, .canceled:
            return nil
        case .none:
            (estimatedTime, delay) = (nil, nil)
        case .estimate(let time, let seconds):
            (estimatedTime, delay) = (time, seconds)
        }

        return Arrival(
            stopId: stopId,
            route: route,
            trip: trip,
            scheduledTime: scheduledDate,
            estimatedTime: estimatedTime,
            delay: delay,
            realtimeAvailable: estimatedTime != nil,
            stopSequence: visit.stopTime.stopSequence
        )
    }

    /// Real-time estimate of a visit from the feed's updates, matching its trip run first
    func realtimeEstimate(
        for visit: ScheduledVisit,
        trip: Trip,
        scheduledDate: Date,
        updates: [TripUpdate],
        lookup: inout StaticLookup
    ) async throws -> RealtimeEstimate {
        guard !updates.isEmpty else { return .none }
        let tripStopTimes = try await lookup.stopTimes(tripId: trip.id)
        guard
            let firstDeparture = tripStopTimes.first?.departureTime,
            let update = findMatchingTripUpdate(
                for: trip,
                firstDepartureTime: firstDeparture,
                serviceDate: TransitClock.serviceDateString(visit.serviceDay),
                in: updates
            ) else
        {
            return .none
        }
        if update.trip.scheduleRelationship == .canceled {
            return .canceled
        }
        return realtimeEstimate(
            for: visit.stopTime,
            scheduledDate: scheduledDate,
            tripStopTimes: tripStopTimes,
            serviceDay: visit.serviceDay,
            update: update
        )
    }

    /// Trip updates for arrivals: real-time is optional, so a failing or stale feed gives the
    /// timetable instead of an error
    func tripUpdatesForArrivals() async -> (updates: [TripUpdate], status: RealtimeStatus) {
        do {
            let feed = try await realtimeService.fetchTripUpdateFeed()
            return (feed.updates, .available(feedTime: feed.timestamp))
        } catch {
            Logger.network.warning("Real-time trip updates unavailable: \(error.localizedDescription)")
            return ([], .unavailable)
        }
    }

    /// Sorted by best time, without exact duplicates: different trip IDs with the same route,
    /// destination, direction and time are the same service published twice
    static func deduplicated(_ arrivals: [Arrival]) -> [Arrival] {
        var seenKeys = Set<String>()
        return arrivals
            .sorted { $0.bestTime < $1.bestTime }
            .filter { arrival in
                let headsign = arrival.trip.headsign ?? ""
                let direction = arrival.trip.directionId ?? 0
                let time = Int(arrival.bestTime.timeIntervalSince1970)
                return seenKeys.insert("\(arrival.route.id)_\(headsign)_\(direction)_\(time)").inserted
            }
    }

    // MARK: - Trip Details

    /// The service day a trip is running on around `now`: today's run unless yesterday's is still
    /// on the road after midnight
    func serviceDay(for trip: Trip, stopTimes: [StopTime], at now: Date) async throws -> Date {
        let days = TransitClock.activeServiceDays(at: now)
        for serviceDay in days {
            guard try await scheduleService.activeServiceIds(onServiceDay: serviceDay).contains(trip.serviceId) else {
                continue
            }
            if
                let last = stopTimes.last,
                let end = TransitClock.date(gtfsTime: last.arrivalTime, serviceDay: serviceDay),
                end >= now.addingTimeInterval(-Self.lateBusLookBehind)
            {
                return serviceDay
            }
        }
        return days[0]
    }

    /// Real-time data for a trip: its update and vehicle, fetched together. Real-time is optional,
    /// so feed failures give nil instead of an error.
    func fetchRealtimeData(
        trip: Trip,
        stopTimes: [StopTime],
        serviceDay: Date
    ) async -> (tripUpdate: TripUpdate?, vehiclePosition: VehiclePosition?) {
        // Two tasks rather than `async let`: with Swift 6.1, `async let` of a `try?` aborts the process
        // here ("freed pointer was not the last allocation")
        let updatesTask = Task { try? await realtimeService.fetchTripUpdateFeed().updates }
        let positionsTask = Task { try? await realtimeService.fetchVehiclePositions() }
        let updates = await updatesTask.value ?? []
        let positions = await positionsTask.value ?? []

        let tripUpdate = stopTimes.first.flatMap { first in
            findMatchingTripUpdate(
                for: trip,
                firstDepartureTime: first.departureTime,
                serviceDate: TransitClock.serviceDateString(serviceDay),
                in: updates
            )
        }
        let vehiclePosition = Self.vehicle(
            for: trip,
            firstDepartureTime: stopTimes.first?.departureTime,
            update: tripUpdate,
            in: positions
        )
        return (tripUpdate, vehiclePosition)
    }

    /// The vehicle running a trip: by trip ID, by the matched update's trip or vehicle, or by
    /// route + start time when the feeds use other trip IDs
    nonisolated static func vehicle(
        for trip: Trip,
        firstDepartureTime: String?,
        update: TripUpdate?,
        in positions: [VehiclePosition]
    ) -> VehiclePosition? {
        if let byTrip = positions.first(where: { $0.trip?.tripId == trip.id }) {
            return byTrip
        }
        if
            let updateTripId = update?.trip.tripId,
            let byUpdate = positions.first(where: { $0.trip?.tripId == updateTripId })
        {
            return byUpdate
        }
        if
            let vehicleId = update?.vehicle?.id, !vehicleId.isEmpty,
            let byVehicle = positions.first(where: { $0.vehicle.id == vehicleId })
        {
            return byVehicle
        }
        guard let firstDepartureTime else { return nil }
        return positions.first { position in
            position.trip?.routeId == trip.routeId && position.trip?.startTime == firstDepartureTime
        }
    }

    /// Stop-by-stop arrivals of a trip on a service day, with real-time where the feed has it
    func buildTripStopArrivals(
        stopTimes: [StopTime],
        trip: Trip,
        route: Route,
        serviceDay: Date,
        tripUpdate: TripUpdate?
    ) -> [Arrival] {
        stopTimes.compactMap { stopTime -> Arrival? in
            guard let scheduledDate = TransitClock.date(gtfsTime: stopTime.departureTime, serviceDay: serviceDay) else {
                return nil
            }
            let estimate = realtimeEstimate(
                for: stopTime,
                scheduledDate: scheduledDate,
                tripStopTimes: stopTimes,
                serviceDay: serviceDay,
                update: tripUpdate
            )
            let (estimatedTime, delay): (Date?, Int?) = if case .estimate(let time, let seconds) = estimate {
                (time, seconds)
            } else {
                (nil, nil)
            }
            return Arrival(
                stopId: stopTime.stopId,
                route: route,
                trip: trip,
                scheduledTime: scheduledDate,
                estimatedTime: estimatedTime,
                delay: delay,
                realtimeAvailable: estimatedTime != nil,
                stopSequence: stopTime.stopSequence
            )
        }
    }

    /// Share of the trip done: the vehicle's current stop among the trip's stops (sequences need
    /// not be numbered 1...n)
    nonisolated func calculateTripProgress(vehiclePosition: VehiclePosition?, stopTimes: [StopTime]) -> Double? {
        guard
            let current = vehiclePosition?.currentStopSequence,
            let index = stopTimes.firstIndex(where: { $0.stopSequence == current }),
            !stopTimes.isEmpty else
        {
            return nil
        }
        return Double(index + 1) / Double(stopTimes.count)
    }
}

/// Per-query memo of static lookups, as many arrivals share trips and routes
struct StaticLookup {
    let scheduleService: ScheduleService
    let routeService: RouteService
    private var trips: [String: Trip?] = [:]
    private var routes: [String: Route?] = [:]
    private var tripStopTimes: [String: [StopTime]] = [:]

    init(scheduleService: ScheduleService, routeService: RouteService) {
        self.scheduleService = scheduleService
        self.routeService = routeService
    }

    mutating func trip(id: String) async throws -> Trip? {
        if let cached = trips[id] {
            return cached
        }
        let trip = try await scheduleService.fetchTrip(id: id)
        trips[id] = trip
        return trip
    }

    mutating func route(id: String) async throws -> Route? {
        if let cached = routes[id] {
            return cached
        }
        let route = try await routeService.fetchRoute(id: id)
        routes[id] = route
        return route
    }

    mutating func stopTimes(tripId: String) async throws -> [StopTime] {
        if let cached = tripStopTimes[tripId] {
            return cached
        }
        let stopTimes = try await scheduleService.fetchStopTimes(tripId: tripId)
        tripStopTimes[tripId] = stopTimes
        return stopTimes
    }
}
