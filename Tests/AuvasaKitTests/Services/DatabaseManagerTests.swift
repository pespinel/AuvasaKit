import Foundation
import Testing
@testable import AuvasaKit

@Suite("Database file")
struct DatabaseManagerTests {
    private func gtfs(trip: String) -> GTFSFixture {
        GTFSFixture(trips: [.init(id: trip, route: "1", stops: [("A", "10:00:00"), ("S", "10:10:00")])])
    }

    private func client(at url: URL) -> AuvasaClient {
        AuvasaClient(configuration: .init(databaseManager: DatabaseManager(storeURL: url)))
    }

    @Test("A new timetable in its own file leaves the one in use alone, and is still there when reopened")
    func separateFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let oldURL = folder.appendingPathComponent("old.sqlite")
        let newURL = folder.appendingPathComponent("new.sqlite")

        let oldDatabase = DatabaseManager(storeURL: oldURL)
        try await GTFSImporter(databaseManager: oldDatabase).importGTFSData(zipData: gtfs(trip: "OLD").zip())
        let newDatabase = DatabaseManager(storeURL: newURL)
        try await GTFSImporter(databaseManager: newDatabase).importGTFSData(zipData: gtfs(trip: "NEW").zip())

        let old = AuvasaClient(configuration: .init(databaseManager: oldDatabase))
        #expect(try await old.fetchTrips(routeId: "1").map(\.id) == ["OLD"])
        #expect(try await client(at: newURL).fetchTrips(routeId: "1").map(\.id) == ["NEW"])
    }
}
