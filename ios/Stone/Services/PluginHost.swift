import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Runs Stone's apps: WebAssembly modules bundled in Stone's own build
/// (Apps/NAME/app.wasm, with a release.txt naming the project and check-in
/// it was built from and its sha256, as an OCX release does), each off until
/// the person switches it on in the Apps list (plan on stone forum
/// df2aca7b58, step 1; contract agreed on d584e578b6). Stone never runs code
/// fetched from a repository. Each page request runs the module once,
/// CGI-style (StoneWasm), and the module's imports are answered here:
///
/// - `fossil` {"args", "input", "file"?, "repository"?}: a Fossil command on
///   the repository, signed with its own login (-U), "{file}" replaced by a
///   file holding "file"'s bytes. Reply {"status", "output", "error"}.
/// - `query` {"sql", "args", "repository"?}: a read; "?" takes each arg in
///   turn. Reply {"rows": [[TEXT]]}.
/// - `projects` {}: reply {"names", "projects"}, the repositories on this
///   phone; each project entry has "name", "project_code", "web_url" and
///   "login".
/// - `sync` {"repository"?}: syncs that repository now, or once more right
///   after a running sync, as after an app's own write. Reply {"state":
///   "started"} at once; the app looks for what it wanted (a check-in, a
///   post) with `query`.
/// - `fetch` {"url"}: reply {"status", "type", "body"} (5 MB at most), or
///   {"error"}.
/// - `media` {"action": play|pause|status, "url", "title"}: Stone's player
///   (PodcastPlayer: background audio, lock screen). Reply {"state",
///   "title", "position", "duration"}.
///
/// "repository" names a repository on this phone; without it, calls go to
/// the app's own project's repository, when it's on the phone. Nothing else
/// on the phone is reachable.
enum PluginHost {
    /// One repository a plugin may reach.
    struct Place {
        let name: String
        let path: String
        let login: String
        /// The repository's Fossil project code: its identity. `name` is a label.
        let code: String
        /// Its server's web address, without credentials; empty with no server.
        var url: String = ""
        /// The remote as saved (server, mount and login; no password) and
        /// the repository's id for its password and chat view, for
        /// chat_read. Never given to an app.
        var remote: String = ""
        var repoID: UUID?
    }

    /// What a run's imports may reach: the app's project's repository, if
    /// it's on the phone, and the others. Never changed after it's made, so
    /// any thread may read it.
    final class Context: @unchecked Sendable {
        let home: Place?
        let others: [Place]
        /// This run answers a POST from the app's own page, so ocx_host_v1
        /// writes may go ahead (docs/wasm-host.md: never on GET or HEAD).
        let writable: Bool
        /// The app's name (Apps/NAME), whose cache references this run uses.
        let app: String

        init(home: Place?, others: [Place], writable: Bool = false, app: String = "") {
            self.home = home
            self.others = others
            self.writable = writable
            self.app = app
        }

        func place(_ name: String?) -> Place? {
            guard let name, !name.isEmpty else { return home }
            if let home, home.name == name { return home }
            return others.first { $0.name == name }
        }
    }

    /// One bundled app: Apps/NAME/ in Stone's bundle.
    struct App: Identifiable, Hashable {
        let name: String
        let project: String
        /// The Fossil project code of the app's repository, from release.txt.
        let projectCode: String
        let checkin: String
        let sha256: String
        let module: URL
        var id: String { name }
        var title: String { name.capitalized }
    }

    /// Stone's bundled apps, by name. release.txt holds "project NAME",
    /// "project-code CODE", "check-in HASH" and a sha256sum line for app.wasm.
    static let apps: [App] = {
        guard let root = Bundle.main.url(forResource: "Apps", withExtension: nil),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap { name in
            let folder = root.appendingPathComponent(name)
            guard let text = try? String(contentsOf: folder.appendingPathComponent("release.txt"), encoding: .utf8) else {
                return nil
            }
            var project = "", code = "", checkin = "", sha256 = ""
            for line in text.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: " ").map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "project": project = parts[1]
                case "project-code": code = parts[1].lowercased()
                case "check-in": checkin = parts[1]
                default: if parts[1] == "app.wasm" { sha256 = parts[0].lowercased() }
                }
            }
            guard !sha256.isEmpty, !code.isEmpty else { return nil }
            return App(name: name, project: project, projectCode: code, checkin: checkin, sha256: sha256,
                       module: folder.appendingPathComponent("app.wasm"))
        }
    }()

    /// The app's module, or nil when its bytes don't match release.txt.
    static func module(_ app: App) -> [UInt8]? {
        guard let data = try? Data(contentsOf: app.module) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return digest == app.sha256 ? [UInt8](data) : nil
    }

    /// The UserDefaults key of the app's switch (off until switched on).
    static func switchKey(_ app: App) -> String { "app.on.\(app.name)" }

    /// Plugin runs happen here, one at a time, off the main thread.
    /// Each gets a fresh instance. To limit memory use, only the last
    /// module stays loaded (about 21 MB for Console).
    static let queue = DispatchQueue(label: "org.beagleboard.stone.plugins")

    /// A repo's label for apps (the `projects` call and `repository`
    /// arguments): the last part of its server address, such as
    /// "ocx-console", or its file's name when it has no server. Only a
    /// label: an app's repository is found by project code (`context`).
    nonisolated static func label(remoteURL: String?, fileName: String) -> String {
        if let remoteURL, let url = URL(string: remoteURL) {
            let last = (url.lastPathComponent as NSString).deletingPathExtension
            if !last.isEmpty && last != "/" { return last }
        }
        return (fileName as NSString).deletingPathExtension
    }

    /// A repository file's Fossil project code (config 'project-code'),
    /// which never changes; empty if unreadable. Read once per file: the
    /// Apps list asks for every repository's code for each app on each
    /// redraw, on the main thread, and a read can wait up to 2 s on a
    /// sync's write lock (STONE_QUERY_BUSY_MS). Keyed by path and the
    /// file's number, so a repository cloned again under the same name is
    /// read afresh.
    nonisolated static func projectCode(_ path: String) -> String {
        let number = (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? Int
        let key = "\(path)#\(number ?? -1)"
        if let known = codes.get(key) { return known }
        let code = FossilQuery.rows(path, "SELECT value FROM config WHERE name='project-code'").first?.first?.lowercased() ?? ""
        if !code.isEmpty, number != nil { codes.set(key, code) }
        return code
    }
    /// Each repository's unversioned sync as an app's run sees it, by path:
    /// RepoStore sets it (opt-in, a sync's refusal) and PluginHost.place
    /// seeds it from the saved Repo. Read on the module's queue, so locked.
    final class UVSyncState: @unchecked Sendable {
        static let shared = UVSyncState()
        private let lock = NSLock()
        private var states: [String: (on: Bool, refused: String?)] = [:]
        func set(_ path: String, on: Bool, refused: String?) {
            lock.lock(); states[path] = (on, refused); lock.unlock()
        }
        func get(_ path: String) -> (on: Bool, refused: String?) {
            lock.lock(); defer { lock.unlock() }
            return states[path] ?? (false, nil)
        }
    }
    private static let codes = CodeCache()
    private final class CodeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var known: [String: String] = [:]
        func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return known[key] }
        func set(_ key: String, _ code: String) { lock.lock(); known[key] = code; lock.unlock() }
    }
    @MainActor
    static func place(_ repo: Repo, _ store: RepoStore) -> Place {
        let path = store.fileURL(for: repo).path
        UVSyncState.shared.set(path, on: repo.uvSync == true, refused: repo.uvRefused)
        return Place(name: label(remoteURL: repo.remoteURL, fileName: repo.fileName),
                     path: path, login: ConversationStore.login(for: repo), code: projectCode(path),
                     url: RemoteSiteView.siteURL(repo)?.absoluteString ?? "",
                     remote: repo.remoteURL ?? "", repoID: repo.id)
    }

    /// The app's repository is the one place whose project code is exactly
    /// the app's; with none, or with two (ambiguous), it has none. Names
    /// never decide it: a same-named repository is another project.
    nonisolated static func context(_ app: App, _ all: [Place]) -> Context {
        let matches = all.filter { !$0.code.isEmpty && $0.code == app.projectCode }
        let home = matches.count == 1 ? matches[0] : nil
        return Context(home: home, others: all.filter { $0.code != app.projectCode }, app: app.name)
    }

    @MainActor
    static func context(_ app: App, _ store: RepoStore) -> Context {
        context(app, store.repos.map { place($0, store) })
    }
    /// Runs one request through the module, on `queue`. As on the server,
    /// PATH_INFO is the page's path below the app, and SCRIPT_NAME the app's
    /// base: empty here, since the app is the root of stone-plugin://plugin,
    /// so a link to SCRIPT_NAME + "/thread" works on both (stone forum
    /// 0008865ba1: Stone always said PATH_INFO=/ before).
    static func run(_ module: [UInt8], _ context: Context, method: String, path: String = "/", query: String,
                    body: Data, contentType: String, ownPage: Bool = false) async -> WasmRunner.Result {
        let queued = DispatchTime.now().uptimeNanoseconds
        return await withCheckedContinuation { continuation in
            queue.async {
                let queueMS = Double(DispatchTime.now().uptimeNanoseconds - queued) / 1e6
                let env = environment(context, method: method, path: path, query: query, body: body, contentType: contentType)
                let fossilMS = Double(DispatchTime.now().uptimeNanoseconds - queued) / 1e6 - queueMS
                let run = Context(home: context.home, others: context.others, writable: method == "POST" && ownPage,
                                  app: context.app)
                let unmanaged = Unmanaged.passRetained(run)
                defer { unmanaged.release() }
                let input = String(decoding: body, as: UTF8.self)
                let key = apps.first { $0.name == context.app }?.sha256
                var result = WasmRunner.run(module, key: key, env: env, input: input, host: answer, context: unmanaged.toOpaque())
                result.queueMS = queueMS
                result.fossilMS = fossilMS
                continuation.resume(returning: result)
            }
        }
    }

    /// A run's CGI environment. With the app's repository (found by project
    /// code), the host API's FOSSIL_REPOSITORY (its label), FOSSIL_USER
    /// (the login Stone writes as), FOSSIL_CAPABILITIES (that login's in
    /// the clone) and FOSSIL_URL (its server's address, for links to its
    /// pages), so an app doesn't guess them (stone forum a12d40ff97).
    static func environment(_ context: Context, method: String, path: String, query: String,
                            body: Data, contentType: String) -> [String] {
        var env = ["REQUEST_METHOD=\(method)", "QUERY_STRING=\(query)", "PATH_INFO=\(path.isEmpty ? "/" : path)", "SCRIPT_NAME=",
                   "CONTENT_LENGTH=\(body.count)", "CONTENT_TYPE=\(contentType)",
                   "GATEWAY_INTERFACE=CGI/1.1", "SERVER_SOFTWARE=Stone"]
        if let home = context.home {
            let caps = FossilQuery.rows(home.path, "SELECT cap FROM user WHERE login = \(FossilQuery.quote(home.login))").first?.first ?? ""
            env += ["FOSSIL_REPOSITORY=\(home.name)", "FOSSIL_USER=\(home.login)", "FOSSIL_CAPABILITIES=\(caps)"]
            if !home.url.isEmpty { env.append("FOSSIL_URL=\(home.url)") }
            // Whether syncs carry this repository's unversioned files (the
            // app asked with <meta name="stone-uv-sync" content="on">), and
            // why the server last refused this phone's, if it did. Present
            // at all only in a Stone that can sync them.
            let uv = UVSyncState.shared.get(home.path)
            env.append("STONE_UV_SYNC=\(uv.on ? "on" : "off")")
            if let why = uv.refused { env.append("STONE_UV_SYNC_REFUSED=\(why)") }
        }
        return env
    }
    /// StoneWasm's host callback: answers one import, as malloc'd JSON.
    static let answer: stone_wasm_host_fn = { context, name, request in
        guard let context, let name, let request else { return nil }
        let host = Unmanaged<Context>.fromOpaque(context).takeUnretainedValue()
        let call = String(cString: name)
        let fields = (try? JSONSerialization.jsonObject(with: Data(String(cString: request).utf8))) as? [String: Any] ?? [:]
        let reply: [String: Any]
        switch call {
        case "fossil":
            reply = fossil(fields, host)
            // A failed import is often why an app's page fails: keep its cause.
            if let status = reply["status"] as? Int, status != 0 {
                let command = (fields["args"] as? [Any])?.first as? String ?? "?"
                let why = (reply["error"] as? String ?? "").split(separator: "\n").first.map(String.init) ?? ""
                HangLog.appFault("fossil \(command) \(why.prefix(80))",
                                 "An app's fossil \(command) failed in \(fields["repository"] as? String ?? "its repository"): \(why.prefix(300))")
            }
        case "query": reply = query(fields, host)
        case "projects": reply = projects(host)
        case "sync": reply = sync(fields, host)
        case "ocx_host_v1.fossil":
            reply = HostV1.fossil(fields, host)
            if let failure = reply["error"] as? [String: Any] {
                let operation = fields["operation"] as? String ?? "?"
                HangLog.appFault("v1 \(failure["code"] ?? "")",
                                 "An app's fossil \(operation) gave \(failure["code"] ?? ""): \(failure["message"] ?? "")")
            }
        case "ocx_host_v1.fetch": reply = HostV1Calls.fetch(fields)
        case "ocx_host_v1.media": reply = HostV1Calls.media(fields, host)
        case "ocx_host_v1.cache":
            reply = HostCache.answer(fields, host)
        case "fetch": reply = fetch(fields)
        case "media": reply = media(fields, host)
        default: return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        return strdup(String(decoding: data, as: UTF8.self))
    }

    /// The `projects` reply: "names" as before, and "projects", each with
    /// its label, project code and "web_url" (its web address without
    /// credentials, null with no server), as the host API names them, so
    /// an app links to another project's pages on that project's own server
    /// (stone forum a12d40ff97). "login" is the login Stone signs with in
    /// that clone. Each repository was cloned under its own login, so an app
    /// checks rights there for that login, not for its own FOSSIL_USER
    /// (Console Dev, Dec 12: the Console's picker kept only repositories
    /// whose clone knew the Console's login).
    static func projects(_ host: Context) -> [String: Any] {
        let all = (host.home.map { [$0] } ?? []) + host.others
        let entries: [[String: Any]] = all.map { place in
            let web: Any = place.url.isEmpty ? (NSNull() as Any) : (place.url as Any)
            return ["name": place.name, "project_code": place.code, "web_url": web, "login": place.login]
        }
        return ["names": all.map(\.name), "projects": entries]
    }
    /// `sync`: an app starts its repository's sync, or another's it sees in
    /// `projects` (Console Dev, Dec 13: the Lab's ci= can name a check-in
    /// the phone's clone doesn't have yet). It goes the way an app's post
    /// does (HostV1.wrote, RepoStore.syncAfterAppPost), so calls during a
    /// sync make one more sync, not one each. It answers at once: runs share
    /// one queue, and waiting out a sync there would hold every app's pages.
    /// A sync sends only what's already on the phone, so any request may ask.
    static func sync(_ fields: [String: Any], _ host: Context) -> [String: Any] {
        guard let place = host.place(fields["repository"] as? String) else {
            return ["error": "This phone doesn't carry that repository."]
        }
        let path = place.path
        DispatchQueue.main.async { NotificationCenter.default.post(name: HostV1.wrote, object: path) }
        return ["state": "started"]
    }

    static func fossil(_ fields: [String: Any], _ host: Context) -> [String: Any] {
        guard let place = host.place(fields["repository"] as? String) else {
            return ["status": 1, "output": "", "error": "This phone doesn't carry that repository."]
        }
        var args = (fields["args"] as? [Any])?.compactMap { $0 as? String } ?? []
        // --args reads more arguments from a file, which could name Fossil's
        // own sql command past the check below; it would crash Stone.
        if args.contains(where: { $0 == "--args" || $0.hasPrefix("--args=") }) {
            return ["status": 1, "output": "", "error": "Stone doesn't take --args from an app."]
        }
        // Fossil takes its global options (--utc, --chdir DIR, -U X, ...)
        // anywhere before the command, so ["--utc", "sql", ...] would pass
        // the check below and run Fossil's own sql in process, writable and
        // with .shell. An app names its command first (wasm-runtime's
        // report, from run 6b3bb44abc's review of its W.21).
        if let first = args.first, first.hasPrefix("-") {
            return ["status": 1, "output": "", "error": "The command comes first, before any option."]
        }
        let rule: Allowed
        switch check(args, login: place.login) {
        case .failure(let refused): return ["status": 1, "output": "", "error": refused.why]
        case .success(let allowed): rule = allowed
        }
        guard !rule.writes || host.writable else {
            return ["status": 1, "output": "", "error": "fossil \(args.prefix(2).joined(separator: " ")) writes, so it runs only for a POST from the app's own page."]
        }
        // Fossil runs `sqlite3` for any unique prefix of it, "sql" included.
        if let first = args.first, first.count >= 2, "sqlite3".hasPrefix(first) {
            return sql(args, input: fields["input"] as? String ?? "", path: place.path)
        }
        var file: URL?
        if let encoded = fields["file"] as? String, let bytes = Data(base64Encoded: encoded) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-file-\(UUID().uuidString)")
            if (try? bytes.write(to: url)) != nil {
                file = url
                args = args.map { $0 == "{file}" ? url.path : $0 }
            }
        }
        defer { if let file { try? FileManager.default.removeItem(at: file) } }
        // Fossil runs in process with no stdin, so input reaches it as a
        // file in place of "-", Fossil's name for stdin (the Console renders
        // each post with `test-markdown-render --safe -`; forum b8f7b45dab).
        var inputFile: URL?
        defer { if let inputFile { try? FileManager.default.removeItem(at: inputFile) } }
        if let input = fields["input"] as? String, !input.isEmpty {
            guard args.contains("-") else {
                return ["status": 1, "output": "", "error": "Stone passes input only to sql, or as the file named \"-\"."]
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-input-\(UUID().uuidString)")
            guard (try? Data(input.utf8).write(to: url)) != nil else {
                return ["status": 1, "output": "", "error": "Stone couldn't hold the input in a file."]
            }
            inputFile = url
            args = args.map { $0 == "-" ? url.path : $0 }
        }
        if rule.repository, let problem = ensureUser(place) {
            return ["status": 1, "output": "", "error": problem]
        }
        if rule.writes { WriteGap.wait() }
        let result = FossilEngine.shared.runNow(rule.repository ? args + ["-U", place.login, "-R", place.path] : args)
        if rule.writes { WriteGap.wrote() }
        // A file the app shared goes out now, as an app's post does
        // (HostV1.wrote), when its repository syncs unversioned files.
        if result.succeeded, args.prefix(2) == ["uv", "add"], UVSyncState.shared.get(place.path).on {
            let path = place.path
            DispatchQueue.main.async { NotificationCenter.default.post(name: HostV1.wrote, object: path) }
        }
        return ["status": Int(result.exitCode), "output": result.succeeded ? result.output : "",
                "error": result.succeeded ? "" : result.output]
    }

    /// The Fossil commands an app may run, keyed "command" or "command
    /// subcommand" (exact names), with the options each takes: only what
    /// apps use (the Console: sql, sha3sum, uv add, tag add/cancel of its
    /// console-name tag, test-markdown-render). Everything else runs in
    /// Stone's own process and can harm it: `shell` shuts SQLite down
    /// (crashing readers on other threads), `json query` runs any
    /// statement and can write, `ui` and `server` block every Fossil call,
    /// and global options such as --chdir or --vfs act on all of Stone.
    /// Options are matched exactly ("-as" and "--as=X" are refused), and
    /// no argument an app gives may start with "-" unless it is a listed
    /// option or "-" itself: Fossil reads its global options anywhere,
    /// before any command sees the value an option was meant to take.
    /// Consecutive app writes start at least `seconds` apart, for every app.
    /// Each Fossil write commits, and SQLite's busy handler retries on a
    /// backoff, so commits back to back keep a reader's retries landing in
    /// the next one until its 2 s timeout ends it (the Console's cards, an
    /// app's query, Stone's own reads). stone-media's manifest import writes
    /// a ticket per file, 2,925 of them in one POST. Measured on Linux,
    /// readers alongside back-to-back commits: up to 5 ms apart, reads fail
    /// at 2 s; 10 ms, none fail but waits reach 1.5 s; 50 ms, none fail and
    /// the longest wait is 38 ms (scripts/linux-query-lock-driver.c GAP_MS).
    /// Reads are never delayed.
    enum WriteGap {
        static let seconds = 0.05
        private static let lock = NSLock()
        private static var last = Date.distantPast

        /// Sleeps out what's left of the gap since the last app write ended.
        /// On PluginHost.queue, never the main thread.
        static func wait() {
            lock.lock()
            let left = seconds - Date().timeIntervalSince(last)
            lock.unlock()
            if left > 0 { Thread.sleep(forTimeInterval: left) }
        }

        static func wrote() {
            lock.lock()
            last = Date()
            lock.unlock()
        }
    }

    struct Allowed {
        var flags: Set<String> = []
        var valued: Set<String> = []
        /// Its other arguments name files: only the app's own "{file}" or
        /// "-" (its input), never a path in Stone's container, which uv
        /// add would then sync to the server.
        var filesOnly = false
        /// The first plain argument must be this (tag: the Console's own
        /// tag; any other could rewrite a check-in's comment, author or
        /// branch, signed as Stone's login).
        var firstArgument: String?
        /// It writes, so only a run answering a POST from the app's own
        /// page may run it (Context.writable), as for ocx_host_v1 writes.
        var writes = false
        /// It takes -R and -U (the sum commands take neither and would
        /// refuse Stone's).
        var repository = true
        /// A ticket write: its plain arguments are FIELD VALUE pairs, the
        /// fields only the media record pattern's (stone-media
        /// docs/record-pattern.md); `ticket set` names a full ticket id
        /// first, and --uuid-override takes only a full id.
        var ticket = false
    }

    /// The ticket fields an app may write: Fossil's stock fields that the
    /// media record pattern uses (+icomment appends).
    static let ticketFields: Set<String> = ["type", "status", "title", "comment", "icomment", "+icomment"]

    static func isTicketID(_ text: String) -> Bool {
        text.count == 40 && text.allSatisfy { "0123456789abcdef".contains($0) }
    }
    static let allowed: [String: Allowed] = [
        "sql": Allowed(flags: ["--readonly"]),
        "test-markdown-render": Allowed(flags: ["--safe"], filesOnly: true),
        "sha3sum": Allowed(filesOnly: true, repository: false),
        "sha1sum": Allowed(filesOnly: true, repository: false),
        "uv add": Allowed(valued: ["--as"], filesOnly: true, writes: true),
        "uv cat": Allowed(),
        "uv list": Allowed(),
        // --glob PATTERN only filters the names read (Fossil 2.26
        // unversioned.c: "name GLOB %Q"); Airport Game lists its log so.
        // --all adds deleted names, which an app's query of unversioned can
        // already read; the Console picks unused image names with it.
        "uv ls": Allowed(flags: ["--all"], valued: ["--glob"]),
        "tag add": Allowed(flags: ["--raw"], firstArgument: "console-name", writes: true),
        "tag cancel": Allowed(flags: ["--raw"], firstArgument: "console-name", writes: true),
        // stone-media's records (stone run 92e392368a, Dec 11): import a feed
        // or manifest, update a record, append a copy: or sha3: line.
        "ticket add": Allowed(flags: ["-q"], valued: ["--uuid-override"], writes: true, ticket: true),
        "ticket set": Allowed(flags: ["-q"], writes: true, ticket: true),
    ]

    /// The rule for an app's Fossil arguments, or why Stone refuses them.
    /// The command must be listed (any prefix of sqlite3 from two letters
    /// counts as sql, Stone's reader); -R, "--" and every unlisted option
    /// are refused anywhere, since Fossil reads an option wherever it
    /// stands and the first one wins over Stone's own -R and -U; -U and
    /// --user too, since Stone signs with the app's login itself.
    static func check(_ args: [String], login: String) -> Result<Allowed, AppRefusal> {
        func no(_ why: String) -> Result<Allowed, AppRefusal> { .failure(AppRefusal(why: why)) }
        guard let first = args.first else { return no("Name a Fossil command.") }
        let command = first.count >= 2 && "sqlite3".hasPrefix(first) ? "sql" : first
        var rest = args.dropFirst().makeIterator()
        var key = command
        if allowed[command] == nil, ["uv", "tag", "ticket"].contains(command), let sub = rest.next() {
            key = "\(command) \(sub)"
        }
        guard let rule = allowed[key] else { return no("Stone doesn't let an app run fossil \(key).") }
        var plain: [String] = []
        while let arg = rest.next() {
            if arg == "-" || arg == "{file}" { plain.append(arg); continue }
            guard arg.hasPrefix("-") else {
                if rule.filesOnly { return no("fossil \(key) takes only the app's {file} or - as a file.") }
                plain.append(arg)
                continue
            }
            if rule.flags.contains(arg) { continue }
            if rule.valued.contains(arg) {
                guard let value = rest.next(), !value.hasPrefix("-") else {
                    return no("\(arg) needs a value that doesn't start with -.")
                }
                if arg == "--uuid-override", !isTicketID(value) {
                    return no("--uuid-override takes a ticket id: 40 lowercase hex digits.")
                }
                continue
            }
            // Stone appends -U itself, and Fossil refuses a second -U
            // ("unrecognized command-line option", 2.26 and 2.28), so an
            // app's own always failed (wasm-runtime's W.27 report).
            if arg == "-U" || arg == "--user" {
                return no("Stone signs an app's Fossil commands as \(login) itself; leave out \(arg).")
            }
            return no("Stone doesn't let an app pass \(arg) to fossil \(key).")
        }
        if let wanted = rule.firstArgument, plain.first != wanted {
            return no("fossil \(key) takes only the \(wanted) tag.")
        }
        if rule.ticket {
            var pairs = plain[...]
            if key == "ticket set" {
                guard let id = pairs.first, isTicketID(id) else {
                    return no("fossil ticket set takes a ticket id first: 40 lowercase hex digits.")
                }
                pairs = pairs.dropFirst()
            }
            guard !pairs.isEmpty, pairs.count % 2 == 0 else { return no("fossil \(key) takes FIELD VALUE pairs.") }
            for (k, field) in pairs.enumerated() where k % 2 == 0 && !ticketFields.contains(field) {
                return no("An app may write only the ticket fields \(ticketFields.sorted().joined(separator: ", ")), not \(field).")
            }
        }
        return .success(rule)
    }

    /// Why Stone refused an app's Fossil arguments.
    struct AppRefusal: Error { let why: String }

    /// Why Stone refuses an app's Fossil arguments, or nil to run them.
    static func refusal(_ args: [String], login: String) -> String? {
        if case .failure(let refused) = check(args, login: login) { return refused.why }
        return nil
    }

    /// An app's `fossil sql`, answered by Stone's read-only reader
    /// (stone_fossil_query_shell), never by Fossil's own sql command: in
    /// this process that aborts Stone at about its 11th run ("too many
    /// db_protect() calls") and its sqlite3_shutdown() crashes readers on
    /// other threads (forum b8f7b45dab: opening the Console closed Stone).
    /// The commands are the shell's: the arguments after `sql` that aren't
    /// options, then the script's (sqlArguments, since there is no stdin).
    /// ".mode list|json|quote" sets the format, quote by default as Fossil
    /// sets it; any other dot-command is refused. It only reads.
    static func sql(_ args: [String], input: String, path: String) -> [String: Any] {
        var commands: [String] = []
        var rest = args.dropFirst().makeIterator()
        while let arg = rest.next() {
            if ["-R", "--repository", "-U", "--user"].contains(arg) { _ = rest.next(); continue }
            if !arg.hasPrefix("-") { commands.append(arg) }
        }
        commands += sqlArguments(input)
        var mode = "quote"
        var output = ""
        for command in commands {
            if command.hasPrefix(".") {
                let words = command.split(separator: " ").map(String.init)
                guard words.count == 2, words[0] == ".mode" else {
                    return ["status": 1, "output": "", "error": "Stone answers an app's sql with .mode only, not \(command)"]
                }
                mode = words[1]
                continue
            }
            var outPtr: UnsafeMutablePointer<CChar>? = nil
            let rc = stone_fossil_query_shell(path, command, mode, &outPtr)
            let text = outPtr.map { String(cString: $0) } ?? ""
            if let p = outPtr { free(p) }
            if rc != 0 { return ["status": 1, "output": "", "error": text] }
            output += text
        }
        return ["status": 0, "output": output, "error": ""]
    }

    /// -U needs the login in the clone's own user table; adding it there is
    /// local only (the user table doesn't sync).
    /// A SQL shell script as shell arguments, which it runs in order: each
    /// dot-command line alone, and the SQL lines between them joined.
    static func sqlArguments(_ script: String) -> [String] {
        var out: [String] = []
        var sql: [String] = []
        func flush() {
            let text = sql.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append(text) }
            sql = []
        }
        for line in script.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix(".") { flush(); out.append(line.trimmingCharacters(in: .whitespacesAndNewlines)) } else { sql.append(line) }
        }
        flush()
        return out
    }
    private static func ensureUser(_ place: Place) -> String? {
        guard FossilQuery.rows(place.path, "SELECT 1 FROM user WHERE login = \(FossilQuery.quote(place.login))").isEmpty else {
            return nil
        }
        let made = FossilEngine.shared.runNow(["user", "new", place.login, "", UUID().uuidString, "-R", place.path])
        return made.succeeded ? nil : made.output
    }

    private static func query(_ fields: [String: Any], _ host: Context) -> [String: Any] {
        guard let place = host.place(fields["repository"] as? String) else {
            return ["error": "This phone doesn't carry that repository."]
        }
        guard let sql = fields["sql"] as? String else { return ["error": "no sql"] }
        let args = (fields["args"] as? [Any])?.map { "\($0)" } ?? []
        // A failed query answers {"error": msg}, never {"rows": []}, so an
        // app can tell "nothing there" from "couldn't read" (swk-ai
        // tools/wasm/stone-query-error.md at f1e7a7aa84).
        // SQLite binds args itself (stone_fossil_query_why): "?", "?1",
        // ":name" mean what SQLite says, and a count that differs from the
        // query's parameters fails naming both counts.
        switch FossilQuery.read(place.path, sql, args: args) {
        case .success(let rows): return ["rows": rows]
        case .failure(let failure): return ["error": failure.message]
        }
    }

    static let fetchLimit = 5 * 1024 * 1024

    private static func fetch(_ fields: [String: Any]) -> [String: Any] {
        guard let text = fields["url"] as? String, let url = URL(string: text),
              url.scheme == "https" || url.scheme == "http" else {
            return ["error": "not a web address"]
        }
        var reply: [String: Any] = ["error": "no answer"]
        let done = DispatchSemaphore(value: 0)
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error {
                reply = ["error": error.localizedDescription]
                return
            }
            let http = response as? HTTPURLResponse
            let body = data ?? Data()
            if body.count > fetchLimit {
                reply = ["error": "the answer is over 5 MB"]
                return
            }
            reply = ["status": http?.statusCode ?? 0,
                     "type": http?.value(forHTTPHeaderField: "Content-Type") ?? "",
                     "body": String(decoding: body, as: UTF8.self)]
        }.resume()
        done.wait()
        return reply
    }

    /// Plays url, or, given sha3, the file stone-media put in the host
    /// cache, when it is there (falling back to url when it isn't). The
    /// maintainer, Dec 11: "media playback will play data served by
    /// stone-media." name (the record's name: line) or type (its MIME type)
    /// gives the cached file the extension AVPlayer needs.
    private static func media(_ fields: [String: Any], _ host: Context) -> [String: Any] {
        let action = fields["action"] as? String ?? "status"
        let sha3 = (fields["sha3"] as? String)?.lowercased()
        let cached = action == "play" ? sha3.flatMap {
            HostCache.playable($0, app: host.app, name: fields["name"] as? String ?? "", type: fields["type"] as? String ?? "")
        } : nil
        if action == "play", sha3 != nil, cached == nil, fields["url"] as? String == nil {
            return HostV1.error("not_cached", "\(sha3 ?? "") isn't in the cache, and no url was given")
        }
        let url = cached ?? (fields["url"] as? String).flatMap(URL.init(string:))
        let title = fields["title"] as? String ?? ""
        let now: (state: String, title: String, position: Double, duration: Double) = DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                let player = PodcastPlayer.shared
                switch action {
                case "play":
                    if let url, player.current?.audioURL != url {
                        player.play(PodcastEpisode(title: title.isEmpty ? url.lastPathComponent : title,
                                                   date: nil, audioURL: url), feedTitle: "")
                    } else {
                        player.resume()
                    }
                case "pause":
                    player.pause()
                default:
                    break
                }
                return (state: player.current == nil ? "stopped" : (player.playing ? "playing" : "paused"),
                        title: player.current?.title ?? "",
                        position: player.position,
                        duration: player.duration)
            }
        }
        var reply: [String: Any] = ["state": now.state, "title": now.title, "position": now.position, "duration": now.duration]
        if action == "play", url != nil { reply["source"] = cached != nil ? "cache" : "url" }
        return reply
    }
}

/// The agreed WASM host API's `fossil` call (ollama docs/wasm-host.md,
/// ocx_host_v1), so far its `forum_post` and `markdown` operations: the
/// route the Console takes to post inside Stone, where it has no ocx2
/// (ocx-console forum 8cde6f1077; `received` agreed with OCX in ollama
/// forum fbf5a142e9).
///
/// forum_post records the post in the phone's clone, as Stone's own
/// replies are recorded, and answers at once with received false: the post
/// is durably local, and Stone then syncs that repository in the background
/// (HostV1.wrote), as every OCX node publishes; after the sync Stone reads
/// the exact hash back from the server (RepoStore.confirmAppPosts) and shows
/// a post that never arrives as a failed sync with its cause (maintainer,
/// ocx-console forum ef67c17ab7 and c75f77ce70). Text holding an OCX
/// message is refused, as ocx2 post refuses it (ollama forum 3038d455df).
/// It never
/// pushes inside the call: a push there held every app and Fossil command,
/// and Fossil's push exits 0 even when the server refuses it, so its result
/// can't confirm receipt. `moderated` is false: Fossil's server takes a
/// pushed post only from a login with Check-In (`i`), and never holds a
/// pushed post for moderation.
enum HostV1 {
    /// Posted, with the repository's path as object, when an app's write
    /// is recorded in that clone; PluginView syncs the repository.
    static let wrote = Notification.Name("StoneHostV1Wrote")

    static func error(_ code: String, _ message: String) -> [String: Any] {
        ["error": ["code": code, "message": message]]
    }

    static let textLimit = 1_048_576

    static func fossil(_ fields: [String: Any], _ host: PluginHost.Context) -> [String: Any] {
        guard let operation = fields["operation"] as? String else {
            return error("invalid", "fossil needs an operation")
        }
        let allowed: Set<String>
        switch operation {
        case "markdown": allowed = ["operation", "repository", "text"]
        case "forum_post": allowed = ["operation", "repository", "text", "to", "title"]
        case "chat_read": allowed = ["operation", "repository", "n", "before"]
        case "artifact", "wiki_attach", "conversation_name", "image_store":
            return error("unavailable", "Stone doesn't offer the fossil operation \(operation) yet")
        default: return error("invalid", "no fossil operation \(operation)")
        }
        if let extra = fields.keys.first(where: { !allowed.contains($0) }) {
            return error("invalid", "\(operation) takes no field \(extra)")
        }
        // `repository` is a full Fossil project code; names are only for
        // display (docs/wasm-host.md, OCX in ollama forum 3038d455df).
        let place: PluginHost.Place
        if let given = fields["repository"] {
            // Fossil writes project codes as lowercase hex; a name is no code.
            guard let code = given as? String, isHash(code) else {
                return error("invalid", "repository must be a full Fossil project code in lowercase hex")
            }
            let matches = ((host.home.map { [$0] } ?? []) + host.others).filter { !$0.code.isEmpty && $0.code == code }
            // Two copies of one project are ambiguous, never the first found:
            // neither is open, as with two copies of the app's own (context).
            guard matches.count == 1 else {
                return error("not_found", matches.isEmpty
                    ? "no repository with project code \(code) is open to this app"
                    : "this phone holds two copies of project \(code), so neither is open to this app")
            }
            place = matches[0]
        } else {
            guard let home = host.home else { return error("not_found", "This app's repository isn't on this phone.") }
            place = home
        }
        if operation == "chat_read" { return chatRead(n: fields["n"], before: fields["before"], place) }
        guard let text = fields["text"] as? String else { return error("invalid", "\(operation) needs text") }
        guard text.utf8.count <= textLimit else { return error("limit", "the text is over 1 MiB") }
        switch operation {
        case "markdown": return markdown(text, place)
        default: return forumPost(text, to: fields["to"], title: fields["title"], place, host)
        }
    }

    /// Fossil's safe Markdown rendering, in process, of a file holding the text.
    static func markdown(_ text: String, _ place: PluginHost.Place) -> [String: Any] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v1-markdown-\(UUID().uuidString)")
        guard (try? Data(text.utf8).write(to: url)) != nil else { return error("failed", "Stone couldn't hold the text in a file") }
        defer { try? FileManager.default.removeItem(at: url) }
        let result = FossilEngine.shared.runNow(["test-markdown-render", "--safe", url.path, "-R", place.path])
        guard result.succeeded else { return error("failed", "Fossil couldn't render the Markdown") }
        return ["html": result.output]
    }

    static func isHash(_ s: String) -> Bool {
        (s.count == 40 || s.count == 64) && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// A JSON integer (not a Bool or a number written with a fraction or
    /// exponent) that fits a signed 64-bit value, or nil.
    static func jsonInteger(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber),
              number.stringValue == String(number.int64Value) else { return nil }
        return number.int64Value
    }

    /// RFC 3339 UTC to the second, as chat_read's `as_of`.
    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    /// Whether the bound login holds Chat (C) on its server now: Fossil's
    /// /json/cap as that login. nil when it can't be told: offline, no
    /// answer, or the server answering for someone else (an expired
    /// cookie reads as the guest), even after logging in again.
    static func chatAllowed(_ session: RemoteSession, login: String) async -> Bool? {
        for attempt in 0..<2 {
            if attempt > 0 { await session.forgetLogin() }
            guard let data = try? await session.get("json/cap"),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let payload = object["payload"] as? [String: Any],
                  let flags = payload["permissionFlags"] as? [String: Any] else { return nil }
            guard (payload["name"] as? String)?.caseInsensitiveCompare(login) == .orderedSame else { continue }
            return flags["chat"] as? Bool
        }
        return nil
    }

    /// chat_read (ollama docs/wasm-host.md#chat_read at c6dd160581, the
    /// maintainer's choice B in ocx-console forum 127159f426): up to `n`
    /// lines from the repository's view in ChatCache, never waiting for
    /// new lines, a sync or a refresh. Every call first asks the server
    /// whether the bound login holds Chat now: no cached grant or open
    /// chat wait counts. A confirmed lack is denied and drops the view;
    /// no login, no answer within the ten-second limit, or no view loaded
    /// for this binding (project code, server and login) is unavailable.
    static func chatRead(n given: Any?, before: Any?, _ place: PluginHost.Place) -> [String: Any] {
        guard let n = jsonInteger(given), (1...500).contains(n) else {
            return error("invalid", "chat_read needs n, a whole number from 1 to 500")
        }
        var cursor: Int64?
        if let before {
            guard let id = jsonInteger(before), id > 0 else { return error("invalid", "before must be a positive whole number") }
            cursor = id
        }
        guard !place.remote.isEmpty, !place.login.isEmpty, let repo = place.repoID,
              let password = CredentialStore.password(for: repo),
              let session = RemoteSession(remoteURL: place.remote, password: password) else {
            return error("unavailable", "\(place.name) has no server and saved login on this phone to read its chat")
        }
        final class Answer: @unchecked Sendable {
            let lock = NSLock()
            var value: Bool??
            func set(_ v: Bool?) { lock.lock(); value = .some(v); lock.unlock() }
            var get: Bool?? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        let login = place.login
        let task = Task {
            defer { done.signal() }
            answer.set(await chatAllowed(session, login: login))
        }
        if done.wait(timeout: .now() + 10) == .timedOut {
            task.cancel()
            return error("unavailable", "\(place.name)'s server didn't answer within 10 s")
        }
        switch answer.get {
        case .some(.some(true)): break
        case .some(.some(false)):
            ChatCache.shared.invalidate(repo)
            return error("denied", "\(login) may not read \(place.name)'s chat (it needs Chat, C)")
        default:
            return error("unavailable", "Stone couldn't confirm \(login)'s access to \(place.name)'s chat")
        }
        guard let entry = ChatCache.shared.entry(repo), entry.remote == place.remote,
              entry.code == place.code, entry.seeded, let asOf = entry.currentAt else {
            return error("unavailable", "\(place.name)'s chat isn't loaded on this phone yet")
        }
        let page = ChatCache.page(entry, n: Int(n), before: cursor)
        return ["lines": page.lines.map { ["id": $0.id, "time": $0.time, "from": $0.from, "text": $0.text] as [String: Any] },
                "as_of": rfc3339(asOf), "history_truncated": page.truncated]
    }

    /// One line of text: no control characters (CR and LF included, which
    /// Swift joins as one Character) and no line separators; format
    /// characters such as an emoji's joiner are fine.
    static func isTitle(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 1000 && s.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .control && $0 != "\u{2028}" && $0 != "\u{2029}"
        }
    }

    static func forumPost(_ text: String, to: Any?, title: Any?, _ place: PluginHost.Place,
                          _ host: PluginHost.Context) -> [String: Any] {
        guard host.writable else { return error("denied", "a post is written only for a POST from the app's own page") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return error("invalid", "the post is empty") }
        // Fossil's own readers stop at a NUL, so readers would see less than was checked.
        guard !text.utf8.contains(0) else { return error("invalid", "the post holds a NUL character") }
        // The body is stored exactly as given (the W card), so this reads what OCX will read.
        guard !OCXMessages.holdsMessage(text) else {
            return error("invalid", "forum_post writes no OCX message: that is OCX's own to write")
        }
        let artifact: String
        switch (to, title) {
        case let (parent as String, nil):
            guard isHash(parent) else { return error("invalid", "to must be a full lowercase hash") }
            // A reply can give away a held thread's title in the event and
            // its hash in the G card (wasm-runtime's W.37 review).
            let rows = FossilQuery.rows(place.path, """
                SELECT r.uuid FROM forumpost f JOIN blob b ON b.rid=f.fpid JOIN blob r ON r.rid=f.froot
                WHERE b.uuid=\(FossilQuery.quote(parent))
                  AND f.fpid NOT IN (SELECT rid FROM private)
                  AND f.froot NOT IN (SELECT rid FROM private)
                """)
            guard let root = rows.first?.first, isHash(root) else { return error("not_found", "no forum post \(parent) here") }
            artifact = ConversationArtifact.forumReply(thread: root, inReplyTo: parent, user: place.login, body: text)
        case let (nil, heading as String):
            guard isTitle(heading), !heading.trimmingCharacters(in: .whitespaces).isEmpty else { return error("invalid", "title must be one line of printable text, up to 1000 bytes") }
            artifact = ConversationArtifact.forumThread(title: heading, user: place.login, body: text)
        default:
            return error("invalid", "forum_post takes exactly one of to or title")
        }
        let path = place.path
        let hash: String
        do {
            hash = try PostArtifactWriter.write(artifact, kind: .thread, fossilPath: path)
        } catch PostArtifactWriter.WriteError.workingDirectory {
            return error("failed", "Stone couldn't make a working folder")
        } catch PostArtifactWriter.WriteError.artifactFile {
            return error("failed", "Stone couldn't hold the post in a file")
        } catch PostArtifactWriter.WriteError.unknownOutcome {
            return error("unknown_outcome", "Stone can't tell whether the post was recorded; read the thread before trying again")
        } catch {
            return Self.error("failed", "Stone couldn't record the post")
        }
        AppPosts.add(hash, URL(fileURLWithPath: path).lastPathComponent)
        DispatchQueue.main.async { NotificationCenter.default.post(name: wrote, object: path) }
        return ["hash": hash, "moderated": false, "received": false]
    }
}

/// Posts recorded on this phone that the server hasn't yet confirmed,
/// by repository file name (stable across app updates, unlike the
/// container path), kept across launches; RepoStore.confirmAppPosts
/// checks them after each sync of that repository.
enum AppPosts {
    private static let key = "StoneAppPostsPending"
    private static let lock = NSLock()

    static func clear(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        all.removeValue(forKey: path)
        UserDefaults.standard.set(all, forKey: key)
    }

    static func pending(_ path: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return (UserDefaults.standard.dictionary(forKey: key)?[path] as? [String]) ?? []
    }

    static func add(_ hash: String, _ path: String) {
        lock.lock(); defer { lock.unlock() }
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        var list = (all[path] as? [String]) ?? []
        if !list.contains(hash) { list.append(hash) }
        all[path] = list
        UserDefaults.standard.set(all, forKey: key)
    }

    static func remove(_ hash: String, _ path: String) {
        lock.lock(); defer { lock.unlock() }
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        let list = ((all[path] as? [String]) ?? []).filter { $0 != hash }
        if list.isEmpty { all.removeValue(forKey: path) } else { all[path] = list }
        UserDefaults.standard.set(all, forKey: key)
    }
}
/// OCX protocol 2's message finder, ported from OCX's Messages.find
/// (ollama src/ocx/messages.cr, its cases in spec/ocx/messages_spec.cr),
/// so forum_post refuses text holding an OCX message as ocx2 post does
/// (agreed with OCX, ollama forum 3038d455df). A message is the first
/// fenced block, paired as CommonMark pairs fences, opened by ```json or a
/// bare ``` fence, whose JSON repeats no key at any depth and is an object
/// with "ocx" the whole number 2 and exactly one key besides ocx, to and
/// re, whose value is an object. It works on UTF-8 bytes, as Crystal's
/// strings and regexes do, never on Swift Characters (which join CR LF and
/// combining marks).
enum OCXMessages {
    static func holdsMessage(_ text: String) -> Bool {
        blocks(Array(text.utf8)).contains { isMessage($0) }
    }

    struct Block {
        let opening: [UInt8]
        let content: [UInt8]
    }

    static let backtick = UInt8(ascii: "`"), tilde = UInt8(ascii: "~"), space = UInt8(ascii: " ")

    /// Lines as Crystal's each_line(chomp: true) gives them: split at LF,
    /// a CR before it dropped; a last line with no LF kept whole.
    static func lines(_ b: [UInt8]) -> [ArraySlice<UInt8>] {
        var out: [ArraySlice<UInt8>] = []
        var start = 0
        for i in b.indices where b[i] == 0x0A {
            let end = i > start && b[i - 1] == 0x0D ? i - 1 : i
            out.append(b[start..<end])
            start = i + 1
        }
        if start < b.count { out.append(b[start...]) }
        return out
    }

    /// A line's fence and the bytes after it: up to three spaces, then
    /// three or more backticks or tildes (Messages::OPENING and CLOSING).
    static func fence(_ line: ArraySlice<UInt8>) -> (fence: ArraySlice<UInt8>, rest: ArraySlice<UInt8>)? {
        var i = line.startIndex
        while i < line.endIndex, line[i] == space, i - line.startIndex < 4 { i += 1 }
        guard i - line.startIndex <= 3, i < line.endIndex else { return nil }
        let mark = line[i]
        guard mark == backtick || mark == tilde else { return nil }
        var j = i
        while j < line.endIndex, line[j] == mark { j += 1 }
        guard j - i >= 3 else { return nil }
        return (line[i..<j], line[j...])
    }

    /// Crystal's String#strip: Unicode White_Space at both ends.
    static func strip(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        let scalars = Array(String(decoding: bytes, as: UTF8.self).unicodeScalars)
        guard let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return [] }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: scalars[first...last])
        return Array(String(kept).utf8)
    }

    static func blocks(_ text: [UInt8]) -> [Block] {
        var found: [Block] = []
        var open: ArraySlice<UInt8>?
        var opening: [UInt8] = []
        var held: [ArraySlice<UInt8>] = []
        func content() -> [UInt8] { Array(held.joined(separator: [0x0A])) }
        for line in lines(text) {
            if let current = open {
                if let close = fence(line), close.rest.allSatisfy({ $0 == space || $0 == 0x09 }),
                   close.fence.first == current.first, close.fence.count >= current.count {
                    found.append(Block(opening: opening, content: content()))
                    open = nil
                } else {
                    held.append(line)
                }
            } else if let start = fence(line), !(start.fence.first == backtick && start.rest.contains(backtick)) {
                open = start.fence
                opening = Array(start.fence) + strip(start.rest)
                held = []
            }
        }
        if open != nil { found.append(Block(opening: opening, content: content())) }
        return found
    }

    static func isMessage(_ block: Block) -> Bool {
        guard block.opening == Array("```json".utf8) || block.opening == Array("```".utf8) else { return false }
        guard case .object(let fields)? = JSONScan.value(block.content) else { return false }
        var version: Int64?
        var kinds: [JSONScan.Value] = []
        for (key, value) in fields {
            switch key {
            case Array("ocx".utf8): if case .int(let n) = value { version = n }
            case Array("to".utf8), Array("re".utf8): break
            default: kinds.append(value)
            }
        }
        guard version == 2, kinds.count == 1, case .object = kinds[0] else { return false }
        return true
    }
}

/// One JSON value read as Crystal's JSON::PullParser reads it: RFC 8259,
/// whitespace only space, tab, LF and CR, no lone surrogates, nesting at
/// most 512, and any object that repeats a key (by its bytes) at any depth
/// refused, as OCX's Messages.unrepeated? does. A whole number too big for
/// Int64 reads as .int(nil): Crystal skips it, but can't read it as `ocx`.
enum JSONScan {
    indirect enum Value {
        case object([([UInt8], Value)])
        case array([Value])
        case string([UInt8])
        case int(Int64?)
        case float
        case bool
        case null
    }

    struct Bad: Error {}

    static let maxDepth = 512

    static func value(_ bytes: [UInt8]) -> Value? {
        var scan = Scanner(bytes: bytes)
        do {
            scan.space()
            let v = try scan.value(depth: 0)
            scan.space()
            return scan.at == bytes.count ? v : nil
        } catch {
            return nil
        }
    }

    struct Scanner {
        let bytes: [UInt8]
        var at = 0

        mutating func space() {
            while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
        }

        func peek() -> UInt8? { at < bytes.count ? bytes[at] : nil }

        mutating func expect(_ word: String) throws {
            let w = Array(word.utf8)
            guard at + w.count <= bytes.count, Array(bytes[at..<at + w.count]) == w else { throw Bad() }
            at += w.count
        }

        mutating func value(depth: Int) throws -> Value {
            guard let c = peek() else { throw Bad() }
            switch c {
            case UInt8(ascii: "{"):
                guard depth < maxDepth else { throw Bad() }
                at += 1
                var fields: [([UInt8], Value)] = []
                var keys = Set<[UInt8]>()
                space()
                if peek() == UInt8(ascii: "}") { at += 1; return .object(fields) }
                while true {
                    space()
                    guard peek() == UInt8(ascii: "\"") else { throw Bad() }
                    let key = try string()
                    guard keys.insert(key).inserted else { throw Bad() }
                    space()
                    try expect(":")
                    space()
                    fields.append((key, try value(depth: depth + 1)))
                    space()
                    if peek() == UInt8(ascii: ",") { at += 1; continue }
                    try expect("}")
                    return .object(fields)
                }
            case UInt8(ascii: "["):
                guard depth < maxDepth else { throw Bad() }
                at += 1
                var items: [Value] = []
                space()
                if peek() == UInt8(ascii: "]") { at += 1; return .array(items) }
                while true {
                    space()
                    items.append(try value(depth: depth + 1))
                    space()
                    if peek() == UInt8(ascii: ",") { at += 1; continue }
                    try expect("]")
                    return .array(items)
                }
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try expect("true"); return .bool
            case UInt8(ascii: "f"): try expect("false"); return .bool
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return try number()
            }
        }

        mutating func digits() -> Int {
            let start = at
            while let c = peek(), c >= 0x30, c <= 0x39 { at += 1 }
            return at - start
        }

        mutating func number() throws -> Value {
            let start = at
            if peek() == UInt8(ascii: "-") { at += 1 }
            guard let first = peek(), first >= 0x30, first <= 0x39 else { throw Bad() }
            if first == 0x30 {
                at += 1
                if let next = peek(), next >= 0x30, next <= 0x39 { throw Bad() }
            } else {
                _ = digits()
            }
            var whole = true
            if peek() == UInt8(ascii: ".") {
                at += 1
                guard digits() > 0 else { throw Bad() }
                whole = false
            }
            if peek() == UInt8(ascii: "e") || peek() == UInt8(ascii: "E") {
                at += 1
                if peek() == UInt8(ascii: "+") || peek() == UInt8(ascii: "-") { at += 1 }
                guard digits() > 0 else { throw Bad() }
                whole = false
            }
            guard whole else { return .float }
            return .int(Int64(String(decoding: bytes[start..<at], as: UTF8.self)))
        }

        mutating func hex4() throws -> UInt32 {
            guard at + 4 <= bytes.count else { throw Bad() }
            var n: UInt32 = 0
            for c in bytes[at..<at + 4] {
                switch c {
                case 0x30...0x39: n = n * 16 + UInt32(c - 0x30)
                case 0x41...0x46: n = n * 16 + UInt32(c - 0x41 + 10)
                case 0x61...0x66: n = n * 16 + UInt32(c - 0x61 + 10)
                default: throw Bad()
                }
            }
            at += 4
            return n
        }

        mutating func string() throws -> [UInt8] {
            at += 1
            var out: [UInt8] = []
            while true {
                guard let c = peek() else { throw Bad() }
                at += 1
                switch c {
                case UInt8(ascii: "\""): return out
                case UInt8(ascii: "\\"):
                    guard let e = peek() else { throw Bad() }
                    at += 1
                    switch e {
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
                    case UInt8(ascii: "b"): out.append(0x08)
                    case UInt8(ascii: "f"): out.append(0x0C)
                    case UInt8(ascii: "n"): out.append(0x0A)
                    case UInt8(ascii: "r"): out.append(0x0D)
                    case UInt8(ascii: "t"): out.append(0x09)
                    case UInt8(ascii: "u"):
                        var code = try hex4()
                        if (0xDC00...0xDFFF).contains(code) { throw Bad() }
                        if (0xD800...0xDBFF).contains(code) {
                            guard peek() == UInt8(ascii: "\\") else { throw Bad() }
                            at += 1
                            guard peek() == UInt8(ascii: "u") else { throw Bad() }
                            at += 1
                            let low = try hex4()
                            guard (0xDC00...0xDFFF).contains(low) else { throw Bad() }
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        }
                        guard let scalar = Unicode.Scalar(code) else { throw Bad() }
                        out.append(contentsOf: Array(String(Character(scalar)).utf8))
                    default: throw Bad()
                    }
                default:
                    guard c >= 0x20 else { throw Bad() }
                    out.append(c)
                }
            }
        }
    }
}

/// The host cache, ocx_host_v1 `cache` (ollama docs/wasm-host.md#cache,
/// OCX dev's draft 92080aa471, ollama af92b331e9; Stone's proposal
/// e02ecee61b): verified files named by their SHA3-256, in Stone's caches
/// folder, which iOS (or Stone) may clear at any time. The maintainer,
/// Dec 11: "stone-media needs to offer cached storage for OpenStreetMaps
/// data" and "media playback will play data served by stone-media." Per
/// the Dec 1 boundary (stone forum 3fa2ef3dd3, 5c9af7843f), Stone owns where
/// the cache lives; stone-media decides what to fetch and release.
///
/// - get {sha3, url, size}: start or join a background HTTPS transfer,
///   outside wasm memory; the file is published only after a 2xx answer,
///   the exact size and the SHA3-256 match. Adds the caller's reference.
/// - status {sha3}: {state, received, size, message}, state cached |
///   fetching | failed | absent.
///   On next use, Stone logs interrupted gets and adds as failures without restarting them.
/// - read {sha3, offset, length <= 1 MiB}: verified bytes as base64, short
///   at EOF; not_cached otherwise.
/// - drop {sha3}: releases the caller's reference; the file goes with the
///   last one, and a transfer in flight can't restore it.
/// - add {url, size?}: Stone's proposed addition for files with no known
///   hash yet (podcast episodes); answers the sha3 once cached. See add().
///   drop {url} stops an add in flight.
/// - query {sha3, sql}: Stone's proposed addition (ollama 447ab724bb):
///   read-only SQL on a cached SQLite file such as MBTiles ("in general, we
///   like sqlite as we already have a strong dependency on it"); a BLOB
///   column (tile_data) comes back as padded standard base64, as the host
///   API gives binary values. MBTiles rows are TMS: row = 2^zoom - 1 - y.
///
/// An app sees the files it holds a reference to, and, by an explicit grant,
/// another app's (status, read, query and play only). get and drop need the
/// verified action: a POST from the app's own page (Context.writable).
enum HostCache {
    static let readLimit: Int64 = 1 << 20
    /// Budgets (to be pinned with OCX before migration, wasm-host.md).
    static let entryLimit: Int64 = 512 << 20
    /// 16 GiB in all: the maintainer's choice, Dec 11.
    static let storageLimit: Int64 = 16 << 30
    static let transferSeconds: TimeInterval = 30 * 60
    static let failureLimit = 100

    /// Read grants: app -> apps whose cached files it may read without
    /// holding its own reference (ollama af92b331e9). Airport Game reads
    /// Stone Media's (app `media`) map data. Any app may also get the same
    /// file itself, which joins or reuses the one verified copy: the
    /// maintainer, Dec 11, on Airport Game: "Why shouldn't it be able to
    /// trigger fetches?"
    static let readGrants: [String: Set<String>] = ["airport-game": ["media"]]

    private struct JournalEntry: Codable {
        let op: String
        let key: String
        var kind: String?
        var size: Int64?
        var url: String?
    }

    private static let inFlightFile = directory.appendingPathComponent("in-flight.log")
    private static var journal: FileHandle?
    private static let lock: NSLock = {
        // Static initialization finishes before any caller can take the lock.
        readLeftovers(from: inFlightFile, log: true)
        return NSLock()
    }()

    // Under the lock. Get keys are hashes and add keys always contain a newline.
    private static func inFlightAdd(_ kind: String, _ key: String, _ size: Int64, _ url: String) {
        appendInFlight(JournalEntry(op: "+", key: key, kind: kind, size: size, url: url))
    }

    private static func inFlightRemove(_ key: String) {
        appendInFlight(JournalEntry(op: "-", key: key))
    }

    private static func appendInFlight(_ entry: JournalEntry) {
        do {
            var line = try JSONEncoder().encode(entry)
            line.append(0x0a)
            let handle: FileHandle
            if let journal {
                handle = journal
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: inFlightFile.path) {
                    try Data().write(to: inFlightFile, options: .withoutOverwriting)
                }
                handle = try FileHandle(forWritingTo: inFlightFile)
                try handle.seekToEnd()
                journal = handle
            }
            try handle.write(contentsOf: line)
        } catch {
            HangLog.appFault("cache in-flight write failed", String(describing: error))
        }
    }

    static func loadLeftovers(from file: URL, log: Bool) {
        lock.lock()
        defer { lock.unlock() }
        readLeftovers(from: file, log: log)
    }

    private static func readLeftovers(from file: URL, log: Bool) {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            if log { HangLog.appFault("cache in-flight read failed", String(describing: error)) }
            return
        }
        guard !data.isEmpty else { return }
        let decoder = JSONDecoder()
        var entries: [String: (kind: String, size: Int64, url: String, order: Int)] = [:]
        var skipped = 0
        // Split bytes so even a torn UTF-8 character affects only its own line.
        var lines: [Data] = data.split(separator: 0x0a, omittingEmptySubsequences: false)
        if data.last == 0x0a { lines.removeLast() }
        for (order, line) in lines.enumerated() {
            guard let entry = try? decoder.decode(JournalEntry.self, from: line) else {
                skipped += 1
                continue
            }
            if entry.op == "-" {
                entries[entry.key] = nil
            } else if entry.op == "+", let kind = entry.kind, kind == "get" || kind == "add",
                      let size = entry.size, let url = entry.url {
                entries[entry.key] = (kind, size, url, order)
            } else {
                skipped += 1
            }
        }
        if log && skipped > 0 {
            HangLog.appFault("cache in-flight read failed", "Skipped \(skipped) malformed journal lines")
        }
        // Stone can close after publishing a get but before appending its "-".
        entries = entries.filter { $0.value.kind != "get" || size($0.key) == nil }
        let message = "Stone closed before finishing it"
        for (key, entry) in entries {
            switch entry.kind {
            case "get":
                if failed.count >= failureLimit, let oldest = failed.keys.first { failed[oldest] = nil }
                failed[key] = (message, entry.size)
            case "add":
                addFailed[key] = (message, Date())
                trimAdds()
            default: continue
            }
        }
        if log {
            let leftovers = entries.values.sorted { $0.order < $1.order }
            for kind in ["get", "add"] {
                let urls = leftovers.compactMap { $0.kind == kind ? $0.url : nil }
                guard !urls.isEmpty else { continue }
                let sample = urls.prefix(5).joined(separator: ", ")
                let more = urls.count > 5 ? " and \(urls.count - 5) more" : ""
                let noun = urls.count == 1 ? kind : kind + "s"
                let pronoun = urls.count == 1 ? "it" : "them"
                HangLog.appFault("cache \(kind) cut short",
                                 "The host cache didn't finish \(urls.count) \(noun): Stone closed before finishing \(pronoun). \(sample)\(more)")
            }
        }
        do { try Data().write(to: file) }
        catch {
            if log { HangLog.appFault("cache in-flight write failed", String(describing: error)) }
        }
    }
    private static var tasks: [String: (task: URLSessionDownloadTask, size: Int64, watch: NSKeyValueObservation)] = [:]
    private static var failed: [String: (message: String, size: Int64)] = [:]
    /// At most this many transfers (gets and adds) run at once; the rest
    /// wait in order, answering "fetching" with 0 received. A transfer's
    /// 30-minute limit runs from its start, so a burst (media's Download
    /// all: about 2,900 gets in one POST) mustn't start them all at once.
    static let transferLimit = 4
    private static var waiting: [URLSessionDownloadTask] = []
    private static var started: Set<Int> = []

    /// Queues `task` and starts what fits. Under the lock.
    private static func enqueue(_ task: URLSessionDownloadTask) {
        waiting.append(task)
        startWaiting()
    }

    /// A transfer ended (done, failed or cancelled, started or not): start
    /// the next. Under the lock.
    private static func finished(_ id: Int) {
        started.remove(id)
        startWaiting()
    }

    private static func startWaiting() {
        while started.count < transferLimit, !waiting.isEmpty {
            let task = waiting.removeFirst()
            guard task.state == .suspended else { continue } // cancelled while waiting
            started.insert(task.taskIdentifier)
            task.resume()
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = transferSeconds
        return URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
    }()

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StoneCache", isDirectory: true)
    }
    static var objects: URL { directory.appendingPathComponent("objects", isDirectory: true) }
    static var refs: URL { directory.appendingPathComponent("refs", isDirectory: true) }
    /// Hard links named sha3.EXT for the player, which judges a local file
    /// by its extension; drop of the last reference removes them.
    static var playDirectory: URL { directory.appendingPathComponent("play", isDirectory: true) }

    static func file(_ sha3: String) -> URL { objects.appendingPathComponent(sha3) }

    static func size(_ sha3: String) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file(sha3).path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    static func isKey(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// An app's name as a folder name; empty (no cache) when it has none.
    private static func owner(_ app: String) -> String {
        app.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }) ? app : ""
    }

    private static func ref(_ app: String, _ sha3: String) -> URL {
        refs.appendingPathComponent(app, isDirectory: true).appendingPathComponent(sha3)
    }

    private static func holders(_ sha3: String) -> [String] {
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: refs.path)) ?? []
        return apps.filter { FileManager.default.fileExists(atPath: ref($0, sha3).path) }
    }

    /// Whether app may see sha3: its own reference, or a granted app's.
    static func visible(_ app: String, _ sha3: String) -> Bool {
        let app = owner(app)
        guard !app.isEmpty else { return false }
        if FileManager.default.fileExists(atPath: ref(app, sha3).path) { return true }
        let granted = readGrants[app] ?? []
        return holders(sha3).contains { granted.contains($0) }
    }

    private static let fieldsAllowed: [String: Set<String>] = [
        "get": ["operation", "sha3", "url", "size"], "status": ["operation", "sha3"],
        "read": ["operation", "sha3", "offset", "length"], "drop": ["operation", "sha3", "url"],
        "query": ["operation", "sha3", "sql"], "add": ["operation", "url", "size"],
    ]

    /// A nonnegative whole JSON number (not a boolean), or nil.
    private static func whole(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let int = number.int64Value
        return int >= 0 && number.doubleValue == Double(int) ? int : nil
    }

    static func answer(_ fields: [String: Any], _ host: PluginHost.Context) -> [String: Any] {
        guard let operation = fields["operation"] as? String, let allowed = fieldsAllowed[operation] else {
            return HostV1.error("invalid", "cache needs an operation: get, add, status, read, drop or query")
        }
        if let extra = fields.keys.first(where: { !allowed.contains($0) }) {
            return HostV1.error("invalid", "cache \(operation) takes no field \(extra)")
        }
        if operation == "drop", fields["sha3"] == nil, let text = fields["url"] as? String {
            let app = owner(host.app)
            guard !app.isEmpty, host.writable else { return HostV1.error("denied", "drop needs a POST from the app's own page") }
            return dropAdd(text, app)
        }
        if operation == "add" {
            let app = owner(host.app)
            guard !app.isEmpty else { return HostV1.error("denied", "this app has no cache") }
            guard host.writable else { return HostV1.error("denied", "add needs a POST from the app's own page") }
            guard let text = fields["url"] as? String else { return HostV1.error("invalid", "add needs url") }
            let asked: Int64? = fields["size"] == nil ? entryLimit : whole(fields["size"])
            guard let limit = asked else { return HostV1.error("invalid", "size is a whole number") }
            return add(text, limit, app, sized: fields["size"] != nil)
        }
        guard let sha3 = fields["sha3"] as? String, isKey(sha3) else {
            return HostV1.error("invalid", "cache needs sha3, 64 lowercase hex digits")
        }
        let app = owner(host.app)
        guard !app.isEmpty else { return HostV1.error("denied", "this app has no cache") }
        switch operation {
        case "get":
            guard host.writable else { return HostV1.error("denied", "get needs a POST from the app's own page") }
            guard let text = fields["url"] as? String, let size = whole(fields["size"]) else {
                return HostV1.error("invalid", "get needs url and size")
            }
            return get(sha3, text, size, app)
        case "drop":
            guard host.writable else { return HostV1.error("denied", "drop needs a POST from the app's own page") }
            return drop(sha3, app)
        default:
            guard visible(app, sha3) else {
                return operation == "status" ? absent : HostV1.error("not_cached", "\(sha3) isn't in this app's cache")
            }
            switch operation {
            case "status": return status(sha3)
            case "read":
                guard let offset = whole(fields["offset"]), let length = whole(fields["length"]) else {
                    return HostV1.error("invalid", "read needs offset and length, whole numbers")
                }
                return read(sha3, offset, length)
            default:
                guard let sql = fields["sql"] as? String, !sql.isEmpty else { return HostV1.error("invalid", "query needs sql") }
                return query(sha3, sql)
            }
        }
    }

    static let absent: [String: Any] = ["state": "absent", "received": 0, "size": NSNull(), "message": NSNull()]

    static func status(_ sha3: String) -> [String: Any] {
        if let size = size(sha3) { return ["state": "cached", "received": size, "size": size, "message": NSNull()] }
        lock.lock()
        defer { lock.unlock() }
        if let fetching = tasks[sha3] {
            return ["state": "fetching", "received": max(0, fetching.task.countOfBytesReceived),
                    "size": fetching.size, "message": NSNull()]
        }
        if let failure = failed[sha3] {
            return ["state": "failed", "received": 0, "size": failure.size, "message": failure.message]
        }
        return absent
    }

    /// Fetch's destination rules (wasm-host.md#fetch): HTTPS, no
    /// credentials or fragment, no local, private or special-use address.
    /// Checked on the address as written, here and at each redirect. An IPv4
    /// address in any spelling the resolver takes (127.1, 2130706433,
    /// 0x7f.0.0.1, octal) is judged by its value; IPv6 literals and dotless
    /// names are refused. The address a name resolves to isn't checked yet
    /// (Stone's fetch doesn't either).
    static func allowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.fragment == nil,
              var host = url.host?.lowercased(), !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        if host.contains(":") || host.hasPrefix("[") || !host.contains(".") { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".internal") {
            return false
        }
        var address = in_addr()
        if inet_aton(host, &address) != 0 {
            let v = UInt32(bigEndian: address.s_addr)
            let a = v >> 24, b = (v >> 16) & 0xff, c = (v >> 8) & 0xff
            let refused = a == 0 || a == 10 || a == 127 || a >= 224
                || (a == 169 && b == 254) || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                || (a == 100 && (64...127).contains(b)) || (a == 198 && (18...19).contains(b))
                || (a == 192 && b == 0 && (c == 0 || c == 2)) || (a == 198 && b == 51 && c == 100)
                || (a == 203 && b == 0 && c == 113)
            return !refused
        }
        return true
    }
    final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let hops = (task.taskDescription.flatMap(Int.init) ?? 0) + 1
            task.taskDescription = String(hops)
            if hops <= 3, let url = request.url, HostCache.allowed(url) {
                completionHandler(request)
            } else {
                // Ends at the redirect (not 2xx, so the cache keeps nothing); the
                // mark tells v1 fetch which of the draft's codes to answer.
                task.taskDescription = hops > 3 ? "limit" : "denied"
                completionHandler(nil)
            }
        }
    }

    static func get(_ sha3: String, _ text: String, _ size: Int64, _ app: String) -> [String: Any] {
        guard let url = URL(string: text) else { return HostV1.error("invalid", "url isn't an address") }
        guard allowed(url) else { return HostV1.error("denied", "the cache fetches only public HTTPS addresses") }
        guard size <= entryLimit else { return HostV1.error("limit", "a cached file is at most \(entryLimit) bytes") }
        lock.lock()
        defer { lock.unlock() }
        if let have = self.size(sha3) {
            guard have == size else { return HostV1.error("invalid", "\(sha3) is cached with size \(have)") }
            addRef(app, sha3)
            return ["state": "cached", "received": have, "size": have]
        }
        if let fetching = tasks[sha3] {
            guard fetching.size == size else { return HostV1.error("invalid", "\(sha3) is being fetched with size \(fetching.size)") }
            addRef(app, sha3)
            return ["state": "fetching", "received": max(0, fetching.task.countOfBytesReceived), "size": size]
        }
        guard used() + pending() + size <= storageLimit else {
            return HostV1.error("limit", "the cache holds at most \(storageLimit) bytes")
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        var mine = -1 // this task's identifier, set below before it runs
        let task = session.downloadTask(with: request) { location, response, error in
            // The downloaded file is removed when this returns: check it now,
            // outside the lock (hashing a large file takes a while)...
            let outcome = check(sha3, size, location, response, error)
            lock.lock()
            defer { lock.unlock() }
            finished(mine)
            // ...then publish only if this transfer is still the current one
            // and someone still holds a reference (drop can't be undone).
            guard let current = tasks[sha3], current.task.taskIdentifier == mine else { return }
            current.watch.invalidate()
            tasks[sha3] = nil
            defer { inFlightRemove(sha3) }
            var why = outcome
            if current.task.countOfBytesReceived > size { why = "it sent more than \(size) bytes" }
            if why == nil {
                if holders(sha3).isEmpty { return }
                why = publish(sha3, location)
            }
            if let why {
                if failed.count >= failureLimit, let oldest = failed.keys.first { failed[oldest] = nil }
                failed[sha3] = (why, size)
                HangLog.appFault("cache get failed", "The host cache didn't keep \(text): \(why)")
            }
        }
        mine = task.taskIdentifier
        // Stop a transfer as soon as it passes the size its record gives.
        let watch = task.observe(\.countOfBytesReceived) { observed, _ in
            if observed.countOfBytesReceived > size { observed.cancel() }
        }
        tasks[sha3] = (task, size, watch)
        failed[sha3] = nil
        addRef(app, sha3)
        inFlightAdd("get", sha3, size, text)
        enqueue(task)
        return ["state": "fetching", "received": 0, "size": size]
    }

    // MARK: add: a file whose hash isn't known yet

    /// Transfers by url for add, and what each finished one became.
    /// Keyed by app and url ("APP\nURL"): each app's add is its own.
    private static var adds: [String: (task: URLSessionDownloadTask, limit: Int64, reserve: Int64, watch: NSKeyValueObservation)] = [:]
    /// What a finished add became, kept 10 minutes: long enough for the
    /// app to poll and write its record, short enough that a later add of
    /// a url whose bytes change (podcast ads) is downloaded and hashed anew.
    private static var added: [String: (sha3: String, size: Int64, at: Date)] = [:]
    private static var addFailed: [String: (message: String, at: Date)] = [:]
    static let addMemory: TimeInterval = 10 * 60
    /// Budget reserved for an add with no size given (its limit stays 512 MiB).
    static let addReserve: Int64 = 64 << 20

    /// Bytes reserved by transfers in flight, gets and adds. Under the lock.
    private static func pending() -> Int64 {
        tasks.values.reduce(Int64(0)) { $0 + $1.size } + adds.values.reduce(Int64(0)) { $0 + $1.reserve }
    }

    /// Forgets add results past addMemory, and the oldest beyond failureLimit.
    private static func trimAdds() {
        let cutoff = Date().addingTimeInterval(-addMemory)
        added = added.filter { $0.value.at > cutoff }
        addFailed = addFailed.filter { $0.value.at > cutoff }
        while added.count > failureLimit, let oldest = added.min(by: { $0.value.at < $1.value.at }) { added[oldest.key] = nil }
        while addFailed.count > failureLimit, let oldest = addFailed.min(by: { $0.value.at < $1.value.at }) { addFailed[oldest.key] = nil }
    }

    /// drop {url}: stops this app's add of url, which has no sha3 yet.
    static func dropAdd(_ text: String, _ app: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let key = app + "\n" + text
        if let running = adds.removeValue(forKey: key) {
            inFlightRemove(key)
            running.watch.invalidate()
            running.task.cancel()
        }
        added[key] = nil
        addFailed[key] = nil
        return ["state": "absent"]
    }

    /// add {url, size?}: Stone's proposed addition for media whose record
    /// has no hash yet, such as a podcast episode (stone-media, Dec 11). The
    /// host downloads url (at most size bytes, default the per-file limit),
    /// names the file by its SHA3-256 and adds the caller's reference.
    /// Calling add again with the same url reports progress and then
    /// {"state": "cached", "sha3", "received", "size"}, so the app can write
    /// the sha3: line into its record; from then on it is an ordinary entry.
    static func add(_ text: String, _ asked: Int64, _ app: String, sized: Bool = true) -> [String: Any] {
        guard let url = URL(string: text) else { return HostV1.error("invalid", "url isn't an address") }
        guard allowed(url) else { return HostV1.error("denied", "the cache fetches only public HTTPS addresses") }
        let limit = min(asked, entryLimit)
        let key = app + "\n" + text
        lock.lock()
        defer { lock.unlock() }
        trimAdds()
        if let done = added[key], self.size(done.sha3) != nil {
            addRef(app, done.sha3)
            return ["state": "cached", "sha3": done.sha3, "received": done.size, "size": done.size]
        }
        if let running = adds[key] {
            let expected = running.task.countOfBytesExpectedToReceive
            return ["state": "fetching", "received": max(0, running.task.countOfBytesReceived),
                    "size": expected > 0 ? (expected as Any) : (NSNull() as Any)]
        }
        // A failure is told once to this app; its next add retries.
        if let failure = addFailed.removeValue(forKey: key) {
            return ["state": "failed", "received": 0, "size": NSNull(), "message": failure.message]
        }
        let reserve = sized ? limit : min(limit, addReserve)
        guard used() + pending() + reserve <= storageLimit else {
            return HostV1.error("limit", "the cache holds at most \(storageLimit) bytes")
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        var mine = -1
        let task = session.downloadTask(with: request) { location, response, error in
            var why: String?
            var digest = "", got: Int64 = -1
            if let error {
                why = error.localizedDescription
            } else if let location {
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    why = "HTTP \(http.statusCode)"
                } else {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: location.path)
                    got = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
                    var hex = [CChar](repeating: 0, count: 65)
                    if got < 0 || got > limit { why = "it is \(got) bytes, over \(limit)" }
                    else if stone_fossil_sha3_file(location.path, &hex) != 0 { why = "couldn't read the download" }
                    else { digest = String(cString: hex) }
                }
            } else {
                why = "no file came back"
            }
            lock.lock()
            defer { lock.unlock() }
            finished(mine)
            guard let current = adds[key], current.task.taskIdentifier == mine else { return }
            current.watch.invalidate()
            adds[key] = nil
            defer { inFlightRemove(key) }
            if current.task.countOfBytesReceived > limit { why = "it sent more than \(limit) bytes" }
            if why == nil {
                why = self.size(digest) != nil ? nil : publish(digest, location)
                if why == nil {
                    addRef(app, digest)
                    added[key] = (digest, got, Date())
                }
            }
            if let why {
                addFailed[key] = (why, Date())
                trimAdds()
                HangLog.appFault("cache add failed", "The host cache didn't keep \(text): \(why)")
            }
        }
        mine = task.taskIdentifier
        let watch = task.observe(\.countOfBytesReceived) { observed, _ in
            if observed.countOfBytesReceived > limit { observed.cancel() }
        }
        adds[key] = (task, limit, reserve, watch)
        inFlightAdd("add", key, limit, text)
        enqueue(task)
        return ["state": "fetching", "received": 0, "size": NSNull()]
    }
    /// Bytes held by verified files.
    private static func used() -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: objects.path)) ?? []
        return names.reduce(Int64(0)) { $0 + (size($1) ?? 0) }
    }

    private static func addRef(_ app: String, _ sha3: String) {
        let marker = ref(app, sha3)
        try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: marker.path, contents: Data())
    }

    /// nil when the download is a 2xx answer of exactly size bytes whose
    /// SHA3-256 is sha3; otherwise why not.
    private static func check(_ sha3: String, _ size: Int64, _ location: URL?, _ response: URLResponse?, _ error: Error?) -> String? {
        if let error { return error.localizedDescription }
        guard let location else { return "no file came back" }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return "HTTP \(http.statusCode)" }
        let attributes = try? FileManager.default.attributesOfItem(atPath: location.path)
        let got = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        guard got == size else { return "it is \(got) bytes, not \(size)" }
        var hex = [CChar](repeating: 0, count: 65)
        guard stone_fossil_sha3_file(location.path, &hex) == 0 else { return "couldn't read the download" }
        let digest = String(cString: hex)
        guard digest == sha3 else { return "its SHA3-256 is \(digest), not the one asked for" }
        return nil
    }

    /// Moves a checked download into place, atomically (a rename in the
    /// same folder tree). Under the lock.
    private static func publish(_ sha3: String, _ location: URL?) -> String? {
        guard let location else { return "no file came back" }
        do {
            try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
            let staged = directory.appendingPathComponent("staged-\(sha3)")
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.moveItem(at: location, to: staged)
            if FileManager.default.fileExists(atPath: file(sha3).path) {
                _ = try FileManager.default.replaceItemAt(file(sha3), withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: file(sha3))
            }
        } catch {
            return "couldn't keep it: \(error.localizedDescription)"
        }
        return nil
    }

    static func read(_ sha3: String, _ offset: Int64, _ length: Int64) -> [String: Any] {
        guard length <= readLimit else { return HostV1.error("limit", "length is at most \(readLimit)") }
        guard let total = size(sha3) else { return HostV1.error("not_cached", "\(sha3) isn't in the cache") }
        let count = max(0, min(length, total - offset))
        if count == 0 { return ["data": "", "length": 0] }
        do {
            let handle = try FileHandle(forReadingFrom: file(sha3))
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: Int(count)) ?? Data()
            return ["data": data.base64EncodedString(), "length": data.count]
        } catch {
            return HostV1.error("not_cached", "\(sha3): \(error.localizedDescription)")
        }
    }

    /// Read-only SQL on the cached file: the bridge refuses ATTACH and any
    /// statement that writes (VACUUM INTO included).
    static func query(_ sha3: String, _ sql: String) -> [String: Any] {
        guard size(sha3) != nil else { return HostV1.error("not_cached", "\(sha3) isn't in the cache") }
        switch FossilQuery.read(file(sha3).path, sql) {
        case .success(let rows): return ["rows": rows]
        case .failure(let failure): return HostV1.error("failed", failure.message)
        }
    }

    static func drop(_ sha3: String, _ app: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: ref(app, sha3))
        if holders(sha3).isEmpty {
            if let fetching = tasks.removeValue(forKey: sha3) {
                inFlightRemove(sha3)
                fetching.watch.invalidate()
                fetching.task.cancel()
            }
            failed[sha3] = nil
            try? FileManager.default.removeItem(at: file(sha3))
            let links = (try? FileManager.default.contentsOfDirectory(atPath: playDirectory.path)) ?? []
            for link in links where link.hasPrefix(sha3 + ".") {
                try? FileManager.default.removeItem(at: playDirectory.appendingPathComponent(link))
            }
        }
        return ["state": "absent"]
    }

    /// A playable file URL for sha3 when app may see it and it is cached;
    /// the record's name, else its MIME type, gives the extension.
    static func playable(_ sha3: String, app: String, name: String, type: String) -> URL? {
        guard isKey(sha3), visible(app, sha3), size(sha3) != nil else { return nil }
        var ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty || !ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            ext = UTType(mimeType: type)?.preferredFilenameExtension ?? "mp3"
        }
        let link = playDirectory.appendingPathComponent("\(sha3).\(ext)")
        if !FileManager.default.fileExists(atPath: link.path) {
            try? FileManager.default.createDirectory(at: playDirectory, withIntermediateDirectories: true)
            do { try FileManager.default.linkItem(at: file(sha3), to: link) } catch { return nil }
        }
        return link
    }
}

/// ocx_host_v1 `fetch` and `media`, as OCX dev's draft defines them (ollama
/// docs/wasm-host.md at 92080aa471, #fetch and #media), so apps can move off
/// console_host's older calls. fetch gives the body as base64, so binary
/// answers (map files, images) arrive whole, unlike console_host fetch's
/// text (Airport Game asked for binary fetch, Dec 11).
enum HostV1Calls {
    static let fetchLimit = 5 * 1_048_576

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration, delegate: HostCache.Redirects(), delegateQueue: nil)
    }()

    /// fetch {url}: one HTTPS GET, no cookies or caller headers, public
    /// destinations only (checked again at each of at most 3 redirects),
    /// 10 seconds, 5 MiB after decompression, counted as the bytes arrive.
    /// {status, type, base64}, the status even when it isn't 2xx. Errors:
    /// invalid, denied (a destination, or a redirect to one), limit (size,
    /// time, a 4th redirect), failed (transport).
    /// Not yet as the draft: no per-app allowed origins (Stone has no
    /// release manifest yet), and the address a name resolves to isn't
    /// checked, only the address as written.
    static func fetch(_ fields: [String: Any]) -> [String: Any] {
        if let extra = fields.keys.first(where: { $0 != "url" }) {
            return HostV1.error("invalid", "fetch takes no field \(extra)")
        }
        guard let text = fields["url"] as? String, let url = URL(string: text), url.scheme != nil else {
            return HostV1.error("invalid", "fetch needs url, an address")
        }
        guard HostCache.allowed(url) else {
            return HostV1.error("denied", "fetch reaches only public HTTPS addresses, without credentials or a fragment")
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let collector = Collector(limit: fetchLimit)
        let task = session.dataTask(with: request)
        task.delegate = collector
        task.resume()
        collector.done.wait()
        if let mark = task.taskDescription, mark == "limit" || mark == "denied" {
            return HostV1.error(mark, mark == "limit" ? "more than 3 redirects" : "a redirect to an address fetch may not reach")
        }
        if collector.over { return HostV1.error("limit", "the answer is over 5 MiB") }
        if let error = collector.error {
            if (error as NSError).code == NSURLErrorTimedOut { return HostV1.error("limit", "no answer within 10 seconds") }
            return HostV1.error("failed", error.localizedDescription)
        }
        let http = collector.response as? HTTPURLResponse
        return ["status": http?.statusCode ?? 0,
                "type": http?.value(forHTTPHeaderField: "Content-Type") ?? "",
                "base64": collector.body.base64EncodedString()]
    }

    /// One fetch's bytes, counted as they arrive (after decompression), so
    /// a small compressed answer that expands past the limit is stopped
    /// before it fills memory.
    final class Collector: NSObject, URLSessionDataDelegate {
        let limit: Int
        let done = DispatchSemaphore(value: 0)
        var body = Data()
        var response: URLResponse?
        var error: Error?
        var over = false
        init(limit: Int) { self.limit = limit }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            self.response = response
            if response.expectedContentLength > Int64(limit) {
                over = true
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if body.count + data.count > limit {
                over = true
                dataTask.cancel()
            } else {
                body.append(data)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if !over { self.error = error }
            done.signal()
        }
    }
    /// The app that last started playback: it owns the phone's one player
    /// and alone may pause it or read its status (the draft; sharing that
    /// with other apps waits on the maintainer).
    private static var owner = ""
    /// What the owner started; when the player holds something else (Stone's
    /// own player, console_host media), no app owns it.
    private static var ownerTarget: URL?
    private static let ownerLock = NSLock()

    /// media {operation: play (exactly one of url, sha3; title optional) |
    /// pause | status}. Playback answers {}; status answers state, title,
    /// position and duration (null if unknown). A url follows fetch's
    /// destination rules; a sha3 resolves only within the caller's cache
    /// scope (HostCache.visible).
    static func media(_ fields: [String: Any], _ host: PluginHost.Context) -> [String: Any] {
        guard let operation = fields["operation"] as? String else {
            return HostV1.error("invalid", "media needs an operation: play, pause or status")
        }
        let allowedFields: Set<String> = operation == "play" ? ["operation", "url", "sha3", "title"] : ["operation"]
        if let extra = fields.keys.first(where: { !allowedFields.contains($0) }) {
            return HostV1.error("invalid", "media \(operation) takes no field \(extra)")
        }
        let app = host.app
        guard !app.isEmpty else { return HostV1.error("denied", "this app has no player") }
        switch operation {
        case "play":
            guard (fields["url"] == nil) != (fields["sha3"] == nil) else {
                return HostV1.error("invalid", "play takes exactly one of url and sha3")
            }
            if fields["url"] != nil, !(fields["url"] is String) { return HostV1.error("invalid", "url is text") }
            if fields["sha3"] != nil, !(fields["sha3"] is String) { return HostV1.error("invalid", "sha3 is text") }
            if fields["title"] != nil, !(fields["title"] is String) { return HostV1.error("invalid", "title is text") }
            let url = fields["url"] as? String, sha3 = fields["sha3"] as? String
            let target: URL
            if let sha3 {
                guard HostCache.isKey(sha3) else { return HostV1.error("invalid", "sha3 is 64 lowercase hex digits") }
                guard let file = HostCache.playable(sha3, app: app, name: "", type: "") else {
                    return HostV1.error("not_cached", "\(sha3) isn't in this app's cache")
                }
                target = file
            } else {
                guard let text = url, let address = URL(string: text), HostCache.allowed(address) else {
                    return HostV1.error("denied", "play reaches only public HTTPS addresses")
                }
                target = address
            }
            let title = fields["title"] as? String ?? ""
            ownerLock.lock(); owner = app; ownerTarget = target; ownerLock.unlock()
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    let player = PodcastPlayer.shared
                    if player.current?.audioURL != target {
                        player.play(PodcastEpisode(title: title.isEmpty ? target.lastPathComponent : title,
                                                   date: nil, audioURL: target), feedTitle: "")
                    } else {
                        player.resume()
                    }
                }
            }
            return [:]
        case "pause", "status":
            ownerLock.lock(); let (owns, target) = (owner == app, ownerTarget); ownerLock.unlock()
            let current: URL? = DispatchQueue.main.sync { MainActor.assumeIsolated { PodcastPlayer.shared.current?.audioURL } }
            guard owns, target != nil, current == target else {
                return HostV1.error("denied", "this app doesn't own the player now")
            }
            let now: (state: String, title: String, position: Double, duration: Double) = DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    let player = PodcastPlayer.shared
                    if operation == "pause" { player.pause() }
                    return (state: player.current == nil ? "stopped" : (player.playing ? "playing" : "paused"),
                            title: player.current?.title ?? "", position: player.position, duration: player.duration)
                }
            }
            if operation == "pause" { return [:] }
            return ["state": now.state, "title": now.title, "position": max(0, now.position),
                    "duration": now.duration > 0 ? (now.duration as Any) : (NSNull() as Any)]
        default:
            return HostV1.error("invalid", "media has no operation \(operation)")
        }
    }
}
