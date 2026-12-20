import Foundation

/// Thin, readable Swift face over the `StoneFossil` C bridge.
///
/// Single responsibility: turn Swift calls into Fossil invocations and back,
/// off the main thread. It owns no policy about repositories or UI — it only
/// runs commands and manages the lifetime of the loopback web server.
///
/// The underlying C bridge serializes everything internally, so the engine is
/// safe to call from anywhere; the dedicated queue keeps callers off the main
/// thread and gives us clean `async` ergonomics.
actor FossilEngine {
    static let shared = FossilEngine()

    /// The port the loopback server is currently listening on, if running.
    private(set) var serverPort: Int?

    /// Result of a one-shot Fossil command.
    struct CommandResult {
        let exitCode: Int32
        let output: String
        var succeeded: Bool { exitCode == 0 }
    }

    /// Run a Fossil command (without the leading "fossil"), capturing output.
    /// Example: `run(["clone", url, path])`.
    func run(_ args: [String]) -> CommandResult {
        runNow(args)
    }

    /// `run`, ending a network command whose connection moves no data for
    /// `idleLimit` seconds instead of the bridge's 60 (forum bf03cfb54e).
    /// For Verify This Build's stalled-sync check.
    func run(_ args: [String], idleLimit: Int32) -> CommandResult {
        runNow(args, idleLimit: idleLimit)
    }

    /// `run`, for a caller on a thread of its own that can't await: a
    /// plugin's import (PluginHost), answered while its module runs. The C
    /// bridge serializes Fossil runs itself.
    nonisolated func runNow(_ args: [String], idleLimit: Int32 = 0,
                            onStart: () -> Void = {}) -> CommandResult {
        let network = ["sync", "pull", "push", "clone"].contains(args.first ?? "")
            || args.starts(with: ["uv", "sync"]) || args.starts(with: ["configuration", "pull"])
        // A sync started inside a write on this thread would wait for that
        // write forever (it counts itself): refuse it plainly instead.
        if network, FossilGate.shared.holdsWrite {
            let why = "Stone refused to start fossil \(args.first ?? "") while saving a post on the same thread; that would wait forever."
            HangLog.fault(why)
            return CommandResult(exitCode: -1, output: why)
        }
        if network { FossilGate.shared.enterSync() }
        defer { if network { stone_fossil_release() } }
        onStart()
        return withCArgv(args) { argc, argv in
            var outPtr: UnsafeMutablePointer<CChar>? = nil
            let code = stone_fossil_run_idle(argc, argv, &outPtr, idleLimit)
            let text = outPtr.map { String(cString: $0) } ?? ""
            if let p = outPtr { free(p) }
            return CommandResult(exitCode: code, output: text)
        }
    }

    /// Start the IPv4 loopback web server for the given repository file, or —
    /// if it is already running — retarget it at this repo (same port).
    /// Returns the base URL the WebView should load.
    func startServer(repoPath: String) throws -> URL {
        if let port = serverPort {
            let rc = repoPath.withCString { stone_fossil_server_set_repo($0) }
            if rc == 0, let url = URL(string: "http://127.0.0.1:\(port)/") {
                return url
            }
            // The C-side accept loop can die on its own -- e.g. fd exhaustion
            // under the burst of concurrent connections a large repo's page
            // can open -- without this side finding out until the next
            // attempt to use it. Left alone, every later repo would also hit
            // this same failing retarget path forever, since serverPort never
            // gets corrected: the app would stay wedged for the rest of the
            // session. Forget the stale port and fall through to start a
            // fresh listener instead.
            serverPort = nil
        }
        var port: Int32 = 0
        let rc = repoPath.withCString { stone_fossil_server_start($0, &port) }
        guard rc == 0, let url = URL(string: "http://127.0.0.1:\(port)/") else {
            throw EngineError.serverFailed
        }
        serverPort = Int(port)
        return url
    }

    func stopServer() {
        stone_fossil_server_stop()
        serverPort = nil
    }

    /// Sets Fossil's user, its CA bundle (the bundled cacert.pem, as
    /// SSL_CERT_FILE) and a writable FOSSIL_HOME, synchronously. Called once
    /// from StoneApp.init(), before any sync can start, including one from
    /// a background launch that never shows a screen.
    nonisolated static func configureProcess(user: String) {
        if !user.isEmpty { user.withCString { stone_fossil_set_user($0) } }
        if let ca = Bundle.main.path(forResource: "cacert", ofType: "pem") {
            ca.withCString { stone_fossil_set_ca_file($0) }
        }
        // iOS sets HOME to the read-only sandbox container root, so give
        // Fossil a writable home for its global config DB (~/.fossil).
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            support.path.withCString { stone_fossil_set_home($0) }
        }
    }

    /// Set the identity Fossil attributes clone/commit/sync operations to.
    func setUser(_ user: String) {
        user.withCString { stone_fossil_set_user($0) }
    }

    /// Point Fossil/OpenSSL at a CA bundle (PEM) for verifying https remotes.
    func setCACertificate(path: String) {
        path.withCString { stone_fossil_set_ca_file($0) }
    }

    /// Give Fossil a writable home for its global config DB (~/.fossil). On iOS
    /// the system HOME is the read-only sandbox container root, so we point
    /// FOSSIL_HOME at a writable directory instead.
    func setHome(path: String) {
        path.withCString { stone_fossil_set_home($0) }
    }

    enum EngineError: LocalizedError {
        case serverFailed

        var errorDescription: String? {
            switch self {
            case .serverFailed:
                return "Could not start the local Fossil server (failed to bind a loopback socket). Restarting the app usually clears this."
            }
        }
    }

    // MARK: - C argv marshaling

    /// Convert `[String]` into a C `argv` (NULL-terminated) for the duration of
    /// `body`, freeing all allocations afterward.
    nonisolated private func withCArgv<R>(_ args: [String],
                              _ body: (Int32, UnsafePointer<UnsafePointer<CChar>?>) -> R) -> R {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer { for p in cStrings where p != nil { free(p) } }
        return cStrings.withUnsafeBufferPointer { buf in
            let base = UnsafeRawPointer(buf.baseAddress!)
                .assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            return body(Int32(args.count), base)
        }
    }
}

/// Register writers before competing for the bridge. A sync that was already
/// queued on the mutex must check again once it owns it.
/// The per-thread write depth (holdsWrite) is sound because a write runs
/// synchronously on one queue thread. If a write ever suspends (async) inside
/// its hold, that guard must be revisited.
final class FossilGate: @unchecked Sendable {
    static let shared = FossilGate()
    private let condition = NSCondition()
    private var writers = 0

    func enterSync() {
        while true {
            condition.lock()
            while writers > 0 { condition.wait() }
            condition.unlock()
            stone_fossil_hold()
            condition.lock()
            let admitted = writers == 0
            condition.unlock()
            if admitted { return }
            stone_fossil_release()
        }
    }

    private static let writeKey = "StoneFossilGateWrite"
    /// This thread is inside enterWrite/leaveWrite.
    var holdsWrite: Bool { (Thread.current.threadDictionary[Self.writeKey] as? Int ?? 0) > 0 }

    func enterWrite(_ progress: ReplyProgress?) {
        Thread.current.threadDictionary[Self.writeKey] = (Thread.current.threadDictionary[Self.writeKey] as? Int ?? 0) + 1
        condition.lock()
        writers += 1
        condition.unlock()
        progress?.waiting()
        stone_fossil_hold()
        progress?.saving()
    }

    func leaveWrite() {
        Thread.current.threadDictionary[Self.writeKey] = (Thread.current.threadDictionary[Self.writeKey] as? Int ?? 1) - 1
        stone_fossil_release()
        condition.lock()
        writers -= 1
        if writers == 0 { condition.broadcast() }
        condition.unlock()
    }
}

struct FossilHolder: Sendable {
    let verb: String
    let file: String?
    let since: Date

    static var current: Self? {
        var command: UnsafeMutablePointer<CChar>?
        var repo: UnsafeMutablePointer<CChar>?
        var start = 0.0
        stone_fossil_current(&command, &repo, &start)
        defer { free(command); free(repo) }
        guard let command else { return nil }
        return Self(verb: String(cString: command), file: repo.map { String(cString: $0) },
                    since: Date(timeIntervalSince1970: start))
    }
}
