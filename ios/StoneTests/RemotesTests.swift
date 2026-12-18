import XCTest
@testable import Stone

final class RemotesTests: XCTestCase {
    func testListOmitsDefaultAndPreservesSpacesInURLs() {
        let output = """
        default            https://example.com/main
        mirror             https://example.net/repo with spaces
        a-name-longer-than-the-padding https://example.org/stone
        """
        XCTAssertEqual(RepoStore.parseExtraRemotes(output), [
            .init(name: "mirror", url: "https://example.net/repo with spaces"),
            .init(name: "a-name-longer-than-the-padding", url: "https://example.org/stone")
        ])
    }

    func testEmptyList() {
        XCTAssertTrue(RepoStore.parseExtraRemotes("").isEmpty)
        XCTAssertTrue(RepoStore.parseExtraRemotes("default            https://example.com/main\n").isEmpty)
    }

    func testRemoteNames() {
        XCTAssertNil(RepoStore.remoteNameError("mirror-2"))
        XCTAssertNotNil(RepoStore.remoteNameError("default"))
        XCTAssertNotNil(RepoStore.remoteNameError("mirror two"))
        XCTAssertNotNil(RepoStore.remoteNameError("mirror\ttwo"))
        XCTAssertNotNil(RepoStore.remoteNameError(""))
        XCTAssertNotNil(RepoStore.remoteNameError("mirror*"))
    }

    func testWrongProjectIsAFailureEvenWithArtifactCounts() {
        let output = "Error: wrong project\nRound-trips: 1   Artifacts sent: 0  received: 0\n"
        XCTAssertEqual(RepoStore.extraRemoteStatus(forOutput: output, succeeded: true), .failure("Error: wrong project"))
        XCTAssertEqual(RepoStore.status(forOutput: output), .success(sent: 0, received: 0))
    }

    func testOverallStatusKeepsMainFailure() {
        let main = RepoRemoteSyncResult(name: "Main remote", status: .authFailed("login failed"))
        let extra = RepoRemoteSyncResult(name: "mirror", status: .failure("Error: wrong project"))
        XCTAssertEqual(RepoStore.overallSyncStatus(main: main, extras: [extra]), main.status)
    }

    func testOverallStatusNamesFailedExtra() {
        let main = RepoRemoteSyncResult(name: "Main remote", status: .success(sent: 1, received: 0))
        let extra = RepoRemoteSyncResult(name: "mirror", status: .failure("Error: wrong project"))
        XCTAssertEqual(RepoStore.overallSyncStatus(main: main, extras: [extra]),
                       .failure("Remote mirror: Error: wrong project"))
    }

    func testOverallStatusKeepsMainSuccess() {
        let main = RepoRemoteSyncResult(name: "Main remote", status: .success(sent: 1, received: 2))
        let extra = RepoRemoteSyncResult(name: "mirror", status: .success(sent: 3, received: 4))
        XCTAssertEqual(RepoStore.overallSyncStatus(main: main, extras: [extra]), main.status)
        XCTAssertEqual(RepoStore.overallSyncStatus(main: main, extras: []), main.status)
    }
}
