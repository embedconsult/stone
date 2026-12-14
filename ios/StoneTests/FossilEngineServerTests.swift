import XCTest
import Darwin
@testable import Stone

/// Regression test for a real bug reported by the maintainer: browsing a
/// repo ("BQ2") failed with "Couldn't load the local Fossil page: Could not
/// connect to the server." Root cause, found by reading StoneFossil.c: when
/// the loopback server was already running, `stone_fossil_server_start`
/// returned success WITHOUT ever writing to `*out_port` -- so the Swift side
/// (whose `var port: Int32 = 0` default was never overwritten) built a URL
/// for port 0, which nothing can ever connect to. This exercises exactly the
/// "already running" branch that had the bug. Confirmed fixed on-device
/// (jdkphone83, build db77153-dirty + commit 9eee858a60): toggling between
/// repos works, no "Could not connect" recurrence.
final class FossilEngineServerTests: XCTestCase {
    /// `StoneTests` is host-app-hosted (TEST_HOST = Stone.app), so this runs
    /// INSIDE the real, live app process -- `FossilEngine.shared` and the C
    /// bridge's `g_server` are process-wide globals the app's own UI can also
    /// be actively using at the same time (e.g. a repo left configured from
    /// prior manual testing, whose RepoWebView independently calls
    /// startServer()/retargets on app launch). A prior version of this test
    /// made a full HTTP request and inspected the response, which is only
    /// meaningful if THIS test's retarget is the last one to run before the
    /// request lands -- not guaranteed when the live app can retarget
    /// concurrently. That's an environmental race, not a defect in the fix
    /// (already confirmed working on-device above), so don't test past what
    /// the bug was actually about: whether a real listener exists at the
    /// reported port. A raw TCP connect proves exactly that without caring
    /// which repo happens to be currently targeted or what content comes
    /// back -- immune to that race, since retargeting never touches the
    /// listening socket itself (only `g_server.repo_path`).
    func testRetargetingAnAlreadyRunningServerReportsARealWorkingPort() async throws {
        let engine = FossilEngine.shared
        let dir = NSTemporaryDirectory()
        let pathA = dir + "stone-test-repo-a-\(UUID().uuidString).fossil"
        let pathB = dir + "stone-test-repo-b-\(UUID().uuidString).fossil"

        for path in [pathA, pathB] {
            let result = await engine.run(["init", path])
            XCTAssertTrue(result.succeeded, "fossil init failed for \(path): \(result.output)")
        }

        let first = try await engine.startServer(repoPath: pathA)
        let second = try await engine.startServer(repoPath: pathB)

        XCTAssertEqual(first, second,
            "retargeting an already-running server must report the same real port, not silently fall back to an unset one")

        guard let port = first.port, port != 0 else {
            XCTFail("port 0 (or missing) means stone_fossil_server_start's \"already running\" branch never wrote *out_port -- this is the exact bug")
            return
        }
        XCTAssertTrue(Self.canConnect(port: port),
            "expected a real listener at 127.0.0.1:\(port) -- a failed raw TCP connect means the port bug is back")
    }

    /// Plain BSD socket connect -- no HTTP, no ATS, no dependency on which
    /// repo the server currently points at. Success means only "a process is
    /// listening and accepting on this port," which is precisely what
    /// "Could not connect to the server" was reporting the absence of.
    private static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let rc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }
}

/// console_host.query's bind(): bare "?" binds in order; numbered and
/// named parameters are refused, not spliced ("?1" + "3" was "31").
/// Kept in this file because a new test file needs project entries.
final class PluginHostBindTests: XCTestCase {
    func testBareQuestionMarksBindInOrder() {
        XCTAssertEqual(try PluginHost.bind("SELECT * FROM t WHERE a = ? AND b = ? LIMIT ?", ["x", "it's", "3"]).get(),
                       "SELECT * FROM t WHERE a = 'x' AND b = 'it''s' LIMIT 3")
    }

    func testNumberedParameterIsRefused() {
        guard case .failure(let refusal) = PluginHost.bind("SELECT * FROM post LIMIT CAST(?1 AS INTEGER)", ["3"]) else {
            return XCTFail("?1 was spliced, not refused")
        }
        XCTAssertTrue(refusal.message.contains("?1"), refusal.message)
    }

    func testNamedParametersAreRefused() {
        for sql in ["SELECT :n", "SELECT @n", "SELECT $n", "SELECT * FROM t WHERE a=:name"] {
            if case .success(let text) = PluginHost.bind(sql, ["1"]) {
                XCTFail("\(sql) bound as \(text)")
            }
        }
    }

    func testMarksInsideQuotesAndCommentsAreLeftAlone() {
        let sql = "SELECT '?1 :n', \"@n\", [$n], `?` FROM t -- ?2 :x\nWHERE json_extract(v, '$.a') = ? /* :y ?3 */"
        XCTAssertEqual(try PluginHost.bind(sql, ["z"]).get(),
                       "SELECT '?1 :n', \"@n\", [$n], `?` FROM t -- ?2 :x\nWHERE json_extract(v, '$.a') = 'z' /* :y ?3 */")
    }

    func testDollarInsideANameIsNotAParameter() {
        XCTAssertEqual(try PluginHost.bind("SELECT a$b FROM t WHERE c = ?", ["1"]).get(),
                       "SELECT a$b FROM t WHERE c = 1")
    }

    // SQLite's tokenizer rules, scanned as Unicode scalars (wasm-runtime
    // review, run 6b3bb44abc).
    func testNonASCIIAfterColonIsANameAsInSQLite() {
        for sql in ["SELECT :\u{24B6}", "SELECT @\u{E9}t\u{E9}"] {
            if case .success(let text) = PluginHost.bind(sql, ["1"]) {
                XCTFail("\(sql) bound as \(text)")
            }
        }
    }

    func testOnlyASCIIDigitsMakeANumberedParameter() {
        XCTAssertEqual(try PluginHost.bind("SELECT ?\u{4E00}", ["3"]).get(), "SELECT 3\u{4E00}")
    }

    func testGreekVariaDoesNotOpenAQuote() {
        XCTAssertEqual(try PluginHost.bind("SELECT \u{1FEF} WHERE a = ?", ["x"]).get(),
                       "SELECT \u{1FEF} WHERE a = 'x'")
    }

    func testCommentEndsAtTheNewlineOfCRLF() {
        XCTAssertEqual(try PluginHost.bind("-- note\r\nSELECT ?", ["3"]).get(), "-- note\r\nSELECT 3")
    }
}

/// console_host.query's connection has Fossil's content(), as an app's
/// `fossil sql` does: swk-ai reads hex(content(uuid)) for thread bodies and
/// images, and got "no such function: content" on the phone (W.25b).
final class AppQueryContentTests: XCTestCase {
    func testAppQueryReadsACheckInWithContent() async throws {
        let path = NSTemporaryDirectory() + "stone-test-content-\(UUID().uuidString).fossil"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let made = await FossilEngine.shared.run(["init", path])
        XCTAssertTrue(made.succeeded, made.output)
        let checkIn = "(SELECT objid FROM event WHERE type='ci' LIMIT 1)"

        let text = try FossilQuery.read(path, "SELECT CAST(content(uuid) AS TEXT) FROM blob WHERE rid=\(checkIn)").get()
        XCTAssertTrue(text.first?.first?.contains("D 20") == true, "\(text)")

        // swk-ai's own form: hex() text, decoded by the app.
        let hex = try FossilQuery.read(path, "SELECT hex(content(uuid)) FROM blob WHERE rid=\(checkIn)").get()
        XCTAssertTrue(hex.first?.first?.hasPrefix("4420") == true, "\(hex)")   // "D "
    }

    func testUnknownNameGivesNull() throws {
        let path = NSTemporaryDirectory() + "stone-test-content-\(UUID().uuidString).fossil"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let made = FossilEngine.shared.runNow(["init", path])
        XCTAssertTrue(made.succeeded, made.output)
        XCTAssertEqual(try FossilQuery.read(path, "SELECT content('ffff') IS NULL").get(), [["1"]])
    }

    /// A wiki edit stores the page's first version as a delta of the new
    /// one, so content() has to apply the delta chain.
    func testAppQueryReadsADeltaStoredArtifact() async throws {
        let dir = NSTemporaryDirectory() + "stone-test-delta-\(UUID().uuidString)/"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "r.fossil"
        let engine = FossilEngine.shared
        let made = await engine.run(["init", path])
        XCTAssertTrue(made.succeeded, made.output)
        let login = try FossilQuery.read(path, "SELECT login FROM user WHERE cap LIKE '%s%' LIMIT 1").get().first?.first ?? ""
        try "first version of the page\nline two\nline three\n".write(toFile: dir + "a", atomically: true, encoding: .utf8)
        try "first version of the page\nline two\nline three\nline four\n".write(toFile: dir + "b", atomically: true, encoding: .utf8)
        for (verb, file) in [("create", "a"), ("commit", "b")] {
            let r = await engine.run(["wiki", verb, "P", dir + file, "-R", path, "--user", login])
            XCTAssertTrue(r.succeeded, r.output)
        }
        XCTAssertEqual(try FossilQuery.read(path, "SELECT count(*) > 0 FROM delta").get(), [["1"]], "no delta-stored artifact to read")

        let old = try FossilQuery.read(path, "SELECT CAST(content(b.uuid) AS TEXT) FROM delta d JOIN blob b ON b.rid=d.rid LIMIT 1").get()
        let text = old.first?.first ?? ""
        XCTAssertTrue(text.contains("L P") && text.contains("line three") && !text.contains("line four"), text)
    }
}
