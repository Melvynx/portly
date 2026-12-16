import Foundation
import PortlyCore
import XCTest

final class ConfigSafetyTests: XCTestCase {
    private var directory: URL!
    private var configURL: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-config-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        configURL = directory.appendingPathComponent("config.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func twoWebs() -> PortlyConfig {
        PortlyConfig(projects: [
            Project(id: "prj_lumail", name: "lumail", root: "/tmp", servers: [
                ServerConfig(id: "srv_lumail_web", name: "web", command: "true"),
                ServerConfig(id: "srv_lumail_worker", name: "worker", command: "true"),
            ]),
            Project(id: "prj_sav", name: "sav", root: "/tmp", servers: [
                ServerConfig(id: "srv_sav_web", name: "Web", command: "true"),
            ]),
        ])
    }

    private func corruptCopies() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("config.json.corrupt-") }
    }

    // MARK: - Ambiguous names

    func testBareNameSharedBySeveralServersThrows() {
        let config = twoWebs()
        XCTAssertThrowsError(try config.resolveServer("web")) { error in
            XCTAssertEqual(
                error as? AmbiguousServerError,
                AmbiguousServerError(query: "web", candidates: ["lumail/web", "sav/Web"])
            )
            XCTAssertEqual(
                error.localizedDescription,
                "ambiguous server 'web': matches lumail/web, sav/Web — use project/server"
            )
        }
    }

    func testQualifiedIDAndUniqueNamesStillResolve() throws {
        let config = twoWebs()
        let cases = [
            "sav/web": "srv_sav_web",
            "LUMAIL/WEB": "srv_lumail_web",
            "prj_sav/web": "srv_sav_web",
            "srv_lumail_web": "srv_lumail_web",
            "worker": "srv_lumail_worker",
            "WORKER": "srv_lumail_worker",
        ]
        for (query, id) in cases {
            XCTAssertEqual(try config.resolveServer(query)?.server.id, id, query)
        }
        XCTAssertNil(try config.resolveServer("api"))
        XCTAssertNil(try config.resolveServer("nope/web"))
        XCTAssertNil(try config.resolveServer("sav/worker"))
    }

    // MARK: - Config safety

    func testCorruptConfigIsPreservedAndNeverOverwritten() throws {
        let corrupt = Data(#"{"projects": [ {"id": "prj_1", "name": "lumail", "#.utf8)
        try corrupt.write(to: configURL)

        let store = ConfigStore(url: configURL)
        XCTAssertNotNil(store.loadError)
        let copies = try corruptCopies()
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: copies[0]), corrupt)

        XCTAssertThrowsError(try store.save())
        let saved = store.mutate { $0.projects.append(Project(name: "new", root: "/tmp")) }
        XCTAssertFalse(saved)
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertTrue(store.config.projects.isEmpty, "a failed save must roll back the in-memory change")
        XCTAssertEqual(try Data(contentsOf: configURL), corrupt, "config.json must not be overwritten")

        // A valid hand edit clears the load error and saving works again.
        try ConfigStore.write(twoWebs(), to: configURL)
        store.reloadFromDisk()
        XCTAssertNil(store.loadError)
        store.clearSaveError()
        XCTAssertTrue(store.mutate { $0.apiPort = 9999 })
        XCTAssertNil(store.lastSaveError)
        XCTAssertEqual(ConfigStore.read(from: configURL)?.apiPort, 9999)
        XCTAssertEqual(ConfigStore.read(from: configURL)?.projects.count, 2)
    }

    func testMissingConfigIsCreated() {
        let store = ConfigStore(url: configURL)
        XCTAssertNil(store.loadError)
        XCTAssertNotNil(ConfigStore.read(from: configURL))
    }

    func testSaveKeepsPreviousVersionAsBackup() throws {
        let first = twoWebs()
        try ConfigStore.write(first, to: configURL)
        let backup = ConfigStore.backupURL(for: configURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        let firstBytes = try Data(contentsOf: configURL)

        let store = ConfigStore(url: configURL)
        XCTAssertTrue(store.mutate { $0.apiPort = 9999 })
        XCTAssertEqual(try Data(contentsOf: backup), firstBytes)
        XCTAssertEqual(ConfigStore.read(from: configURL)?.apiPort, 9999)

        // An undecodable file about to be replaced is kept as a corrupt copy,
        // and the last good .bak is not clobbered by it.
        try Data("garbage".utf8).write(to: configURL)
        try ConfigStore.write(first, to: configURL)
        XCTAssertEqual(try corruptCopies().count, 1)
        XCTAssertEqual(try Data(contentsOf: backup), firstBytes)
    }
}
