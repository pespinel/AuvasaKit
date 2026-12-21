import Foundation

/// One bus run on one service day, as the planner sees it: its stops in order with absolute times
struct PlannerRun: Sendable {
    struct Visit: Sendable {
        /// Index into the planner's stop list
        let stop: Int
        /// Seconds since 1970
        var arrival: Int
        var departure: Int
        let sequence: Int
        var canBoard: Bool
        var canAlight: Bool
    }

    let trip: Trip
    let serviceDay: Date
    var visits: [Visit]
    var isRealtime = false
}

/// The bus between two consecutive stops of a run
struct PlannerConnection: Sendable {
    let departure: Int
    let arrival: Int
    let fromStop: Int
    let toStop: Int
    let run: Int
    /// Positions of the two stops in the run's visits
    let fromPosition: Int
    let toPosition: Int
    let canBoard: Bool
    let canAlight: Bool

    /// The same connection travelled backwards in time, for "arrive by" searches: times negated,
    /// ends swapped. A forward scan over these finds the latest departures.
    var reversed: PlannerConnection {
        PlannerConnection(
            departure: -arrival,
            arrival: -departure,
            fromStop: toStop,
            toStop: fromStop,
            run: run,
            fromPosition: toPosition,
            toPosition: fromPosition,
            canBoard: canAlight,
            canAlight: canBoard
        )
    }
}

/// Earliest-arrival Connection Scan bounded by number of rides: for every number of rides up to a
/// maximum it finds the earliest arrival at each stop, which gives the journeys that are best for
/// their number of transfers (fewer transfers, or arriving sooner).
///
/// Reference: Dibbelt, Pajor, Strasser, Wagner, "Connection Scan Algorithm" (2018).
struct ConnectionScan {
    /// How a stop was reached with a given number of rides
    enum Label: Equatable {
        case unreached
        /// Walking from the search's start point
        case start(seconds: Int)
        /// Riding a run from one of its visits to another
        case ride(run: Int, from: Int, to: Int)
        /// Walking from another stop after a ride
        case walk(fromStop: Int, seconds: Int)
    }

    /// A reached target: its stop, the rides it took and when it gets to the end point
    struct Result: Equatable {
        let stop: Int
        let rides: Int
        let arrival: Int
    }

    let stopCount: Int
    /// Walking links between nearby stops: seconds to walk
    let footpaths: [[(stop: Int, seconds: Int)]]
    let maxRides: Int
    /// Seconds to change buses at the same stop
    let transferSlack: Int

    private(set) var earliest: [[Int]] = []
    private(set) var labels: [[Label]] = []

    /// Scans `connections` (sorted by departure) from `startTime`, starting at `sources` (stop and
    /// seconds to walk there) and heading for `targets` (stop and seconds to walk from it to the
    /// end). Returns, for each number of rides, the best target reached, keeping only results that
    /// arrive sooner than every result with fewer rides.
    mutating func run(
        connections: [PlannerConnection],
        runCount: Int,
        startTime: Int,
        sources: [(stop: Int, seconds: Int)],
        targets: [(stop: Int, seconds: Int)],
        latestDeparture: Int
    ) -> [Result] {
        earliest = Array(repeating: Array(repeating: Int.max, count: stopCount), count: maxRides + 1)
        labels = Array(repeating: Array(repeating: .unreached, count: stopCount), count: maxRides + 1)
        for source in sources where startTime + source.seconds < earliest[0][source.stop] {
            earliest[0][source.stop] = startTime + source.seconds
            labels[0][source.stop] = .start(seconds: source.seconds)
        }

        var search = SearchState(targets: targets, runCount: runCount)
        let first = Self.firstIndex(in: connections, departingAtOrAfter: startTime)
        for connection in connections[first...] {
            // Fewer rides are worth showing even when slower, and more rides never arrive later
            // than fewer, so no bus leaving after the best single-ride arrival can help any more
            if connection.departure > latestDeparture || connection.departure >= search.bestSingleRideArrival {
                break
            }
            scan(connection, search: &search)
        }
        return results(targetWalk: search.targetWalk)
    }

    /// What a scan keeps besides the arrivals
    private struct SearchState {
        /// Seconds to walk from each target stop to the end
        var targetWalk: [Int: Int] = [:]
        var bestSingleRideArrival = Int.max
        /// The fewest rides each run has been boarded with, and where
        var boarded: [(rides: Int, position: Int)]

        init(targets: [(stop: Int, seconds: Int)], runCount: Int) {
            for target in targets {
                targetWalk[target.stop] = min(targetWalk[target.stop] ?? .max, target.seconds)
            }
            self.boarded = Array(repeating: (rides: Int.max, position: -1), count: runCount)
        }
    }

    private mutating func scan(_ connection: PlannerConnection, search: inout SearchState) {
        if
            connection.canBoard,
            let rides = boardingRides(at: connection),
            rides < search.boarded[connection.run].rides
        {
            search.boarded[connection.run] = (rides, connection.fromPosition)
        }

        let onBoard = search.boarded[connection.run]
        guard onBoard.rides <= maxRides, connection.canAlight else { return }
        let rides = onBoard.rides
        let ride = Label.ride(run: connection.run, from: onBoard.position, to: connection.toPosition)
        guard reach(connection.toStop, rides: rides, at: connection.arrival, by: ride, search: &search) else { return }

        for path in footpaths[connection.toStop] {
            let walk = Label.walk(fromStop: connection.toStop, seconds: path.seconds)
            reach(path.stop, rides: rides, at: connection.arrival + path.seconds, by: walk, search: &search)
        }
    }

    /// Records reaching a stop if it is sooner than before; returns whether it was
    @discardableResult
    private mutating func reach(
        _ stop: Int,
        rides: Int,
        at time: Int,
        by label: Label,
        search: inout SearchState
    ) -> Bool {
        guard time < earliest[rides][stop] else { return false }
        earliest[rides][stop] = time
        labels[rides][stop] = label
        if rides == 1, let walk = search.targetWalk[stop] {
            search.bestSingleRideArrival = min(search.bestSingleRideArrival, time + walk)
        }
        return true
    }

    /// For each number of rides, the best target reached, if it beats every result with fewer
    private func results(targetWalk: [Int: Int]) -> [Result] {
        var results: [Result] = []
        for rides in 1...maxRides {
            let best = targetWalk
                .compactMap { stop, walk -> Result? in
                    let reached = earliest[rides][stop]
                    guard reached != Int.max else { return nil }
                    return Result(stop: stop, rides: rides, arrival: reached + walk)
                }
                .min { ($0.arrival, $0.stop) < ($1.arrival, $1.stop) }
            if let best, best.arrival < (results.last?.arrival ?? Int.max) {
                results.append(best)
            }
        }
        return results
    }

    /// The fewest rides with which the bus of `connection` can be boarded: someone must be at its
    /// stop by its departure, with time to change buses after a ride
    private func boardingRides(at connection: PlannerConnection) -> Int? {
        for rides in 1...maxRides {
            let ready = earliest[rides - 1][connection.fromStop]
            guard ready != Int.max else { continue }
            let slack = rides > 1 && isRide(labels[rides - 1][connection.fromStop]) ? transferSlack : 0
            if ready + slack <= connection.departure {
                return rides
            }
        }
        return nil
    }

    private func isRide(_ label: Label) -> Bool {
        if case .ride = label {
            return true
        }
        return false
    }

    static func firstIndex(in connections: [PlannerConnection], departingAtOrAfter time: Int) -> Int {
        var low = 0
        var high = connections.count
        while low < high {
            let mid = (low + high) / 2
            if connections[mid].departure < time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// How a stop on a journey's path was reached
    enum Step: Equatable {
        case start
        case ride(run: Int, from: Int, to: Int)
        case walk(fromStop: Int)
    }

    /// The steps from the start to `stop` reached with `rides` rides, start first. Each step goes
    /// back in time, to a stop reached earlier or with one ride fewer, so the walk back ends.
    func path(to stop: Int, rides: Int, runs: [PlannerRun]) -> [(stop: Int, step: Step)] {
        var steps: [(stop: Int, step: Step)] = []
        var current = stop
        var level = rides
        while let back = Self.stepBack(from: labels[level][current], runs: runs) {
            steps.append((current, back.step))
            current = back.stop
            level -= back.rides
        }
        steps.append((current, .start))
        return steps.reversed()
    }

    /// The step a label records, the stop it came from and the rides it used; nil where the
    /// journey starts (results are only made of reached stops)
    private static func stepBack(from label: Label, runs: [PlannerRun]) -> (step: Step, stop: Int, rides: Int)? {
        switch label {
        case .start, .unreached:
            nil
        case .ride(let run, let from, let to):
            (.ride(run: run, from: from, to: to), runs[run].visits[from].stop, 1)
        case .walk(let fromStop, _):
            (.walk(fromStop: fromStop), fromStop, 0)
        }
    }
}
