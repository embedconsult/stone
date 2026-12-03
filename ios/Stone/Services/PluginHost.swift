import CryptoKit
import Foundation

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
/// - `projects` {}: reply {"names"}, the repositories on this phone.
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

        init(home: Place?, others: [Place], writable: Bool = false) {
            self.home = home
            self.others = others
            self.writable = writable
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
    /// which never changes; empty if unreadable.
    nonisolated static func projectCode(_ path: String) -> String {
        FossilQuery.rows(path, "SELECT value FROM config WHERE name='project-code'").first?.first?.lowercased() ?? ""
    }
    @MainActor
    static func place(_ repo: Repo, _ store: RepoStore) -> Place {
        let path = store.fileURL(for: repo).path
        return Place(name: label(remoteURL: repo.remoteURL, fileName: repo.fileName),
                     path: path, login: ConversationStore.login(for: repo), code: projectCode(path),
                     url: RemoteSiteView.siteURL(repo)?.absoluteString ?? "")
    }

    /// The app's repository is the one place whose project code is exactly
    /// the app's; with none, or with two (ambiguous), it has none. Names
    /// never decide it: a same-named repository is another project.
    nonisolated static func context(_ app: App, _ all: [Place]) -> Context {
        let matches = all.filter { !$0.code.isEmpty && $0.code == app.projectCode }
        let home = matches.count == 1 ? matches[0] : nil
        return Context(home: home, others: all.filter { $0.code != app.projectCode })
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
        await withCheckedContinuation { continuation in
            queue.async {
                let env = environment(context, method: method, path: path, query: query, body: body, contentType: contentType)
                let run = Context(home: context.home, others: context.others, writable: method == "POST" && ownPage)
                let unmanaged = Unmanaged.passRetained(run)
                defer { unmanaged.release() }
                let input = String(decoding: body, as: UTF8.self)
                continuation.resume(returning: WasmRunner.run(module, env: env, input: input,
                                                              host: answer, context: unmanaged.toOpaque()))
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
        case "ocx_host_v1.fossil":
            reply = HostV1.fossil(fields, host)
            if let failure = reply["error"] as? [String: Any] {
                let operation = fields["operation"] as? String ?? "?"
                HangLog.appFault("v1 \(failure["code"] ?? "")",
                                 "An app's fossil \(operation) gave \(failure["code"] ?? ""): \(failure["message"] ?? "")")
            }
        case "fetch": reply = fetch(fields)
        case "media": reply = media(fields)
        default: return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        return strdup(String(decoding: data, as: UTF8.self))
    }

    /// The `projects` reply: "names" as before, and "projects", each with
    /// its label, project code and "web_url" (its web address without
    /// credentials, null with no server), as the host API names them, so
    /// an app links to another project's pages on that project's own server
    /// (stone forum a12d40ff97).
    static func projects(_ host: Context) -> [String: Any] {
        let all = (host.home.map { [$0] } ?? []) + host.others
        let entries: [[String: Any]] = all.map { place in
            let web: Any = place.url.isEmpty ? (NSNull() as Any) : (place.url as Any)
            return ["name": place.name, "project_code": place.code, "web_url": web]
        }
        return ["names": all.map(\.name), "projects": entries]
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
        if let problem = ensureUser(place) {
            return ["status": 1, "output": "", "error": problem]
        }
        let result = FossilEngine.shared.runNow(args + ["-U", place.login, "-R", place.path])
        return ["status": Int(result.exitCode), "output": result.succeeded ? result.output : "",
                "error": result.succeeded ? "" : result.output]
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
        return ["rows": FossilQuery.rows(place.path, bind(sql, args))]
    }

    /// The SQL with each "?" outside quotes replaced by the next argument:
    /// a whole number as it is, anything else as a quoted string.
    static func bind(_ sql: String, _ args: [String]) -> String {
        var out = ""
        var next = args.makeIterator()
        var quote: Character?
        for char in sql {
            if let open = quote {
                out.append(char)
                if char == open { quote = nil }
            } else if char == "'" || char == "\"" {
                quote = char
                out.append(char)
            } else if char == "?", let arg = next.next() {
                let whole = !arg.isEmpty && arg.allSatisfy(\.isASCII) && Int(arg) != nil
                out += whole ? arg : FossilQuery.quote(arg)
            } else {
                out.append(char)
            }
        }
        return out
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

    private static func media(_ fields: [String: Any]) -> [String: Any] {
        let action = fields["action"] as? String ?? "status"
        let url = (fields["url"] as? String).flatMap(URL.init(string:))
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
        return ["state": now.state, "title": now.title, "position": now.position, "duration": now.duration]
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
/// (HostV1.wrote), where the sync's own checks show any refusal. It never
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
        case "artifact", "wiki_attach", "conversation_name", "image_store":
            return error("unavailable", "Stone doesn't offer the fossil operation \(operation) yet")
        default: return error("invalid", "no fossil operation \(operation)")
        }
        if let extra = fields.keys.first(where: { !allowed.contains($0) }) {
            return error("invalid", "\(operation) takes no field \(extra)")
        }
        var name: String?
        if let given = fields["repository"] {
            guard let text = given as? String, !text.isEmpty else { return error("invalid", "repository must be a project name") }
            name = text
        }
        // A name two repositories share is ambiguous, never the first found.
        if let name, (host.home.map { [$0] } ?? []).filter({ $0.name == name }).count
            + host.others.filter({ $0.name == name }).count > 1 {
            return error("invalid", "two repositories on this phone are named \(name)")
        }
        guard let place = host.place(name) else {
            return error("not_found", name.map { "This phone doesn't carry \($0)." } ?? "This app's repository isn't on this phone.")
        }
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
        let artifact: String
        switch (to, title) {
        case let (parent as String, nil):
            guard isHash(parent) else { return error("invalid", "to must be a full lowercase hash") }
            let rows = FossilQuery.rows(place.path, """
                SELECT r.uuid FROM forumpost f JOIN blob b ON b.rid=f.fpid JOIN blob r ON r.rid=f.froot
                WHERE b.uuid=\(FossilQuery.quote(parent))
                """)
            guard let root = rows.first?.first, isHash(root) else { return error("not_found", "no forum post \(parent) here") }
            artifact = ConversationArtifact.forumReply(thread: root, inReplyTo: parent, user: place.login, body: text)
        case let (nil, heading as String):
            guard isTitle(heading) else { return error("invalid", "title must be one line of printable text, up to 1000 bytes") }
            artifact = ConversationArtifact.forumThread(title: heading, user: place.login, body: text)
        default:
            return error("invalid", "forum_post takes exactly one of to or title")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v1-post-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            return error("failed", "Stone couldn't make a working folder")
        }
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("post.txt")
        guard (try? Data(artifact.utf8).write(to: file)) != nil else { return error("failed", "Stone couldn't hold the post in a file") }
        // The hash it will have, by either of Fossil's hash policies.
        let engine = FossilEngine.shared
        let names = [engine.runNow(["sha3sum", file.path]), engine.runNow(["sha1sum", file.path])]
            .compactMap { $0.succeeded ? $0.output.split(separator: " ").first.map(String.init) : nil }
            .filter(isHash)
        let bundle = dir.appendingPathComponent("post.bundle")
        let append = engine.runNow(["bundle", "append", bundle.path, file.path, "-R", place.path])
        guard append.succeeded else { return error("failed", "Stone couldn't record the post") }
        _ = engine.runNow(["bundle", "import", bundle.path, "-R", place.path, "--publish", "--force"])
        let found = names.isEmpty ? [] : FossilQuery.rows(place.path,
            "SELECT b.uuid FROM forumpost f JOIN blob b ON b.rid=f.fpid WHERE b.uuid IN (\(names.map(FossilQuery.quote).joined(separator: ",")))")
        guard let hash = found.first?.first else {
            // The import may have committed even if it reported a failure.
            return error("unknown_outcome", "Stone can't tell whether the post was recorded; read the thread before trying again")
        }
        let path = place.path
        AppPosts.add(hash, URL(fileURLWithPath: path).lastPathComponent)
        DispatchQueue.main.async { NotificationCenter.default.post(name: wrote, object: path) }
        return ["hash": hash, "moderated": false, "received": false]
    }
}

/// App posts recorded on this phone that the server hasn't yet confirmed,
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