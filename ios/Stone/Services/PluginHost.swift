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
        /// The remote as saved (its login, no password), and the repository's
        /// id for its password: for forum_post on the server. Never given to
        /// an app.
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
                     url: RemoteSiteView.siteURL(repo)?.absoluteString ?? "",
                     remote: repo.remoteURL ?? "", repoID: repo.id)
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
/// forum_post posts through the server's own checked path, signed in as
/// the repository's login (RemoteSession.forumPost: Fossil's forume2 or
/// forumnew), which applies forum write rights, parent visibility and
/// moderation; the hash is read back from the server, so received is true.
/// With no server, no saved login or no connection it is unavailable, and
/// nothing is written on the phone (agreed with OCX, ollama forum
/// 3038d455df). Text holding an OCX message is refused, as ocx2 post
/// refuses it. A sync then brings the post into the phone's copy.
enum HostV1 {
    /// Posted, with the repository's path as object, when an app's post
    /// is on the server; PluginView syncs the repository to bring it down.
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

    /// Text as Fossil's forum handler takes it (cgi_parameter_trimmed):
    /// leading and trailing whitespace dropped and CR LF made LF, so the OCX
    /// check reads exactly what the server will save.
    static func asFossilTakesIt(_ text: String) -> String {
        var bytes = Array(text.utf8)
        let isSpace: (UInt8) -> Bool = { [0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D].contains($0) }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count, isSpace(bytes[i]) { i += 1 }
        while i < bytes.count {
            if bytes[i] == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 1; continue }
            out.append(bytes[i])
            i += 1
        }
        while let last = out.last, isSpace(last) { out.removeLast() }
        bytes = out
        return String(decoding: bytes, as: UTF8.self)
    }

    static func forumPost(_ given: String, to: Any?, title: Any?, _ place: PluginHost.Place,
                          _ host: PluginHost.Context) -> [String: Any] {
        guard host.writable else { return error("denied", "a post is written only for a POST from the app's own page") }
        // Fossil stops reading a form field at a NUL, so it would save less than was checked.
        guard !given.utf8.contains(0) else { return error("invalid", "the post holds a NUL character") }
        let text = asFossilTakesIt(given)
        guard !text.isEmpty else { return error("invalid", "the post is empty") }
        guard !OCXMessages.holdsMessage(text) else {
            return error("invalid", "forum_post writes no OCX message: that is OCX's own to write")
        }
        let target: (parent: String?, heading: String?)
        switch (to, title) {
        case let (hash as String, nil):
            guard isHash(hash) else { return error("invalid", "to must be a full lowercase hash") }
            target = (hash, nil)
        case let (nil, line as String):
            let heading = asFossilTakesIt(line)
            guard !line.utf8.contains(0), isTitle(heading) else {
                return error("invalid", "title must be one line of text, up to 1000 bytes")
            }
            target = (nil, heading)
        default:
            return error("invalid", "forum_post takes exactly one of to or title")
        }
        guard !place.remote.isEmpty, let id = place.repoID,
              let session = RemoteSession(remoteURL: place.remote, password: CredentialStore.password(for: id)) else {
            return error("unavailable", "\(place.name) has no server to post to from this phone")
        }
        // The server's own forum handler checks rights and moderation, so
        // Stone posts there and waits at most ten seconds for it.
        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var sent = false
            var gaveUp = false
            var reply: [String: Any]?
            /// Whether the POST may go out: never once the caller gave up.
            func send() -> Bool { lock.lock(); defer { lock.unlock() }; if gaveUp { return false }; sent = true; return true }
            /// Gives up; whether the POST had already gone out.
            func giveUp() -> Bool { lock.lock(); defer { lock.unlock() }; gaveUp = true; return sent }
            func set(_ r: [String: Any]) { lock.lock(); reply = r; lock.unlock() }
            var wasSent: Bool { lock.lock(); defer { lock.unlock() }; return sent }
            var answer: [String: Any]? { lock.lock(); defer { lock.unlock() }; return reply }
        }
        let outcome = Outcome()
        let finished = DispatchSemaphore(value: 0)
        let path = place.path
        let name = place.name
        let task = Task {
            defer { finished.signal() }
            do {
                guard let rights = try await session.forumRights() else {
                    outcome.set(HostV1.error("unavailable", "\(name)'s server doesn't say what this login may do"))
                    return
                }
                guard rights.writeForum else {
                    outcome.set(HostV1.error("denied", "this login may not write in \(name)'s forum")); return
                }
                guard rights.read else {
                    // raw/HASH needs Read (o); without it the hash can't be named.
                    outcome.set(HostV1.error("denied", "this login lacks Read (o) on \(name), which Stone needs to name the post's hash")); return
                }
                if let parent = target.parent {
                    guard rights.readForum, try await session.showsForumPost(parent) else {
                        outcome.set(HostV1.error("not_found", "this login can't see that post on \(name)'s server")); return
                    }
                }
                let answer = try await session.forumPost(parent: target.parent, title: target.heading, text: text,
                                                         sending: { outcome.send() })
                switch answer {
                case .refused(let why): outcome.set(HostV1.error("denied", "the server didn't save the post: \(why)"))
                case .noParent: outcome.set(HostV1.error("not_found", "the server has no forum post to reply to there"))
                case .posted(let prefix):
                    guard let bytes = try await session.artifact(prefix), let hash = fullHash(bytes, prefix: prefix) else {
                        outcome.set(HostV1.error("unknown_outcome", "the server took the post but Stone couldn't read its hash back; read the thread before trying again"))
                        return
                    }
                    outcome.set(["hash": hash, "moderated": rights.moderated, "received": true])
                }
            } catch RemoteSession.RemoteError.notAuthenticated {
                outcome.set(outcome.wasSent
                    ? HostV1.error("unknown_outcome", "the server stopped accepting this login after the post was sent; read the thread before trying again")
                    : HostV1.error("denied", "\(name)'s server refused this login"))
            } catch {
                outcome.set(outcome.wasSent
                    ? HostV1.error("unknown_outcome", "the post was sent but no answer came (\(error.localizedDescription)); read the thread before trying again")
                    : HostV1.error("unavailable", "Stone couldn't reach \(name)'s server: \(error.localizedDescription)"))
            }
        }
        if finished.wait(timeout: .now() + 10) == .timedOut {
            let sent = outcome.giveUp()
            task.cancel()
            return sent
                ? error("unknown_outcome", "the server didn't answer within 10 s after the post was sent; read the thread before trying again")
                : error("limit", "the server didn't answer within 10 s; nothing was sent")
        }
        let reply = outcome.answer ?? error("failed", "Stone lost the server's answer")
        if reply["hash"] != nil {
            // The post is on the server; a sync brings it into the phone's copy.
            DispatchQueue.main.async { NotificationCenter.default.post(name: wrote, object: path) }
        }
        return reply
    }

    /// The full hash of artifact bytes the server served for `prefix`, by
    /// either of Fossil's hash policies, or nil if neither starts with it.
    /// Computed here, outside the Fossil lock a sync may hold.
    static func fullHash(_ bytes: Data, prefix: String) -> String? {
        var sha3 = [CChar](repeating: 0, count: 65)
        bytes.withUnsafeBytes { raw in
            stone_sha3_256_hex(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &sha3)
        }
        let three = String(cString: sha3)
        let one = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return [three, one].first { $0.hasPrefix(prefix) }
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
