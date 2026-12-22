# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.4.0] - 2026-12-22

### Added

- `DatabaseManager(storeURL:)` keeps the timetable in a file of its own, so an app can import a new one without touching the one in use

## [1.3.0] - 2026-12-09

### Added

- `planJourney(from:to:time:options:)`: on-device journey planning between two places, leaving at a time or arriving by one, with walks to, from and between stops, up to two transfers by default, several departures, and real-time estimates for journeys starting soon (#18)
- `Journey`, `JourneyLeg`, `JourneyRide`, `JourneyWalk`, `JourneyPlace`, `JourneyTime` and `JourneyOptions`

## [1.2.0] - 2026-12-03

### Added

- `getArrivals(stopId:limit:)` returns the arrivals with a `RealtimeStatus`, so apps can tell when they show the timetable only (#4)
- `TransitClock`: schedule maths in the Europe/Madrid Gregorian calendar, with GTFS service days (#11)
- `RealtimeService.fetchTripUpdateFeed()` with the feed timestamp; concurrent callers share one download for 10 s (#16)

### Fixed

- A late bus stays listed after its scheduled time until its estimate passes; arrivals already past drop out (#3)
- A failing or stale trip updates feed gives the timetable instead of an error (#4, #9)
- Stop updates match by stop sequence first, so loop lines use the right visit (#5)
- A delay carries forward from the last earlier stop with an update, as GTFS-RT specifies; `NO_DATA` stops it (#6)
- Canceled trips, skipped stops and buses already past the stop are no longer listed (#7)
- One malformed feed entity no longer hides the whole feed; the vehicle descriptor is optional (#8)
- Feeds older than 3 minutes are not shown as live, and stale vehicle positions are dropped (#9)
- The route + start time fallback also checks direction and service date (#10)
- Times, service dates and weekdays no longer depend on the device time zone, locale or calendar (#11)
- Trips running after midnight belong to the previous service day (#12)
- Inactive services are filtered in the query, so busy stops no longer come back short (#13)
- `fetchTripUpdates(stopId:)` and `getRealtimeArrivals` match stops through the static stop times and use departure times (#14)
- Trip details find the vehicle when feed trip IDs differ, fetch both feeds at once, and compute progress from the stop index (#15)
- A cancelled request surfaces as `CancellationError`; a dropped connection or 502-504 is retried once (#16)
- `getNextArrivals` no longer borrows real-time data from another trip of the same route when a scheduled trip has no update of its own, which showed arrivals up to two hours early or late
- Static trips in direction 0 reported `directionId` as `nil` instead of `0`

## [1.1.0]

### Added

- `getStopTimes(tripId:)` - Public API to get all stop times for a trip in sequence order
- `APIEndpointConfiguration` - API endpoints are configurable via `AuvasaClient.Configuration`

### Fixed

- Static GTFS import now uses the configured `staticDataURL` instead of always using the default URL
- DocC installation guides pointed to a placeholder repository URL
- `AuvasaKit.version` reported `0.1`
- GTFS static data download URL updated to use direct API endpoint (`http://212.170.201.204:50080/GTFSRTapi/api/GTFSFile`) instead of WordPress file download page
- `getNextArrivals()` now filters trips by active service calendar, preventing duplicate arrivals from inactive holiday/special schedules (NAV, NCH variants)

## [1.0]

### Added

- **Core API**: AuvasaClient public API as main entry point for the SDK
- **Real-Time Features**:
  - Vehicle position tracking with GTFS Real-Time protobuf support
  - Trip updates and arrival predictions
  - Service alerts and notifications
  - Real-time subscriptions with AsyncStream support
  - SubscriptionManager for automatic polling with configurable intervals
- **Static GTFS Data**:
  - Complete GTFS static data models (Stop, Route, Trip, StopTime, Calendar, Shape)
  - CoreData database manager with optimized schema
  - GTFS data importer supporting ZIP/CSV files
  - StopService for stop searches and nearby stops
  - RouteService for route queries
  - ScheduleService for trip and calendar queries
- **Utilities**:
  - AuvasaError enum with comprehensive error handling and LocalizedError support
  - Logger with os.log backend and multiple log levels (debug, info, warning, error)
  - TimeUtils for GTFS time/date parsing and manipulation
  - LocationUtils for geographic calculations (Haversine distance, bearing, bounding box)
  - BoundingBox struct for efficient spatial queries
  - DayOfWeekFlags struct for day-of-week filtering
- **Caching System**:
  - Multi-layer cache with memory and disk storage
  - MemoryCache actor with LRU eviction
  - DiskCache actor with size limits and automatic cleanup
  - CacheManager coordinating both caches
  - Predefined cache policies for different data types
- **Advanced Features** (combining static + real-time data):
  - Arrival model merging schedule with real-time predictions
  - getNextArrivals() showing scheduled and estimated times with delays
  - getTripDetails() providing complete trip information with live updates
  - Trip progress calculation based on current stop sequence
  - Optimized nearby stops search with bounding box queries
- **CI/CD**:
  - GitHub Actions workflow for automated build, test, and lint
  - SwiftLint strict checking with comprehensive rules
  - SwiftFormat for consistent code style
  - Code coverage reporting with Codecov integration
  - Release workflow with automatic changelog parsing

### Changed

- SwiftFormat configuration updated to align with SwiftLint (extensionacl on-extension)
- Updated SwiftProtobuf API from deprecated `serializedData` to `serializedBytes`
- Increased type_body_length warning threshold from 300 to 350 lines

### Fixed

- iOS build compatibility by adding platform-specific conditionals for `Process` usage in GTFSImporter
- GTFSImporter now provides appropriate error messages on iOS with suggestions for ZIP extraction alternatives

### Documentation

- Complete DocC catalog with 7 comprehensive guides
- GitHub Pages deployment workflow for automatic documentation publishing
- Installation guide with SPM integration
- Getting Started tutorial with code examples
- Real-Time Data guide covering vehicle positions, trip updates, and alerts
- Subscriptions guide with AsyncStream patterns and SwiftUI integration
- Static Data guide for GTFS queries (stops, routes, schedules)
- Advanced Search guide with geographic, text, and time-based search patterns

### Technical Details

- iOS 15+ minimum requirement for native async/await and AsyncStream
- Actor-based concurrency for thread-safe operations
- URLSession for networking without external dependencies
- CoreData for efficient GTFS static data storage
- SwiftProtobuf for GTFS Real-Time parsing
