# Journey Planning

Plan trips by bus between two places, on the device, without a backend.

## Overview

``AuvasaClient/planJourney(from:to:time:options:)`` searches the imported timetable for ways to get
from one place to another: a walk to a stop, one or more buses, walks to change buses, and a walk at
the end. It works offline once the static data is imported, and uses real-time estimates for
journeys starting in the next half hour.

```swift
let journeys = try await client.planJourney(
    from: Coordinate(latitude: 41.6520, longitude: -4.7286),  // Plaza Mayor
    to: Coordinate(latitude: 41.6327, longitude: -4.7556),    // Campus Miguel Delibes
    time: .departAt(Date())
)

for journey in journeys {
    print("\(journey.departure) → \(journey.arrival), \(journey.transfers) transfers")
    for leg in journey.legs {
        switch leg {
        case .walk(let walk):
            print("  Walk \(Int(walk.distance)) m")
        case .ride(let ride):
            print("  Line \(ride.route.shortName) from \(ride.from.name) to \(ride.to.name)")
        }
    }
}
```

### Leaving at or arriving by a time

Use ``JourneyTime/departAt(_:)`` to leave at a time, and ``JourneyTime/arriveBy(_:)`` to arrive by
one. Journeys leaving at a time come soonest arrival first; journeys arriving by a time come latest
departure first.

### What you get back

For each search the planner keeps the journeys that are best for their number of transfers: the
fastest one, and slower ones with fewer transfers. It repeats the search just after each best
journey leaves to offer the next departures (``JourneyOptions/alternatives``), and adds walking all
the way when the places are close.

### Options

``JourneyOptions`` sets how far people walk to and from stops (800 m by default) and between stops
to change buses (400 m), the walking speed, the most transfers (2), the time to change buses at the
same stop (60 s), and how far ahead to look for buses (3 hours). Walking distances are straight
lines made a quarter longer for streets; apps can refine walking legs with a walking route.

### How it works

The planner runs the Connection Scan Algorithm over every bus between consecutive stops in the search
window, keeping the earliest arrival at each stop for each number of rides. Arriving by a time is the
same search over the timetable reversed in time. The timetable is read from the database once per
service and kept until ``AuvasaClient/updateStaticData()`` imports new data.

## Topics

### Planning

- ``AuvasaClient/planJourney(from:to:time:options:)``
- ``JourneyTime``
- ``JourneyOptions``

### Results

- ``Journey``
- ``JourneyLeg``
- ``JourneyRide``
- ``JourneyWalk``
- ``JourneyPlace``
