import Foundation

/// Authenticated HTTPS client for a repository's *remote* Fossil server.
///
/// Single responsibility: obtain a Fossil login cookie for one remote and carry
/// it on subsequent requests. Used by the Remote Site view (to open the
/// server's pages already logged in) and the GPCR editor (its `/edit` form).
/// Conversation replies do not go through here: they are artifacts written
/// to the local clone and pushed by sync (ConversationWriter).
///
/// It is deliberately separate from `FossilEngine`: this is ordinary client
/// traffic over `URLSession` (system trust store), not the embedded Fossil C
/// core, so it does not need the bundled `cacert.pem`.
///
/// Cookie policy: the `fossil-<projcode>` cookie lives in this session's own
/// in-memory (ephemeral) jar and is not persisted. Server-side login cookies are
/// short-lived, so we simply re-login on a 401 rather than widening the Keychain
/// surface with a stored cookie.
actor RemoteSession {
    /// Base URL of the remote repository, with any userinfo stripped
    /// (e.g. `https://fossil.example.com/myrepo`).
    private let baseURL: URL
    private let username: String?
    private let password: String?
    private let urlSession: URLSession

    private var loggedIn = false

    enum RemoteError: LocalizedError {
        case notAuthenticated          // 401 / no cookie after login
        case noCredentials             // nothing to log in with
        case http(Int)                 // other non-2xx
        case badResponse
        case postNotAccepted           // 2xx, but the form was silently redisplayed

        var errorDescription: String? {
            switch self {
            case .notAuthenticated:
                return "Not permitted — the login was rejected or lacks access on this repository."
            case .noCredentials:
                return "No remote login is configured. Settings > Commit Author is local-only; use a remote URL containing its login name and save that remote's password when cloning."
            case .http(let code):
                return "The remote returned HTTP \(code)."
            case .badResponse:
                return "The remote returned an unexpected response."
            case .postNotAccepted:
                return "The remote didn't accept the post — it redisplayed the form instead of confirming, which Fossil does silently (HTTP 200) when its same-origin/CSRF check rejects the request."
            }
        }
    }

    /// - Parameters:
    ///   - remoteURL: the repository's remote URL, which may include userinfo
    ///     (`https://user@host/repo`). Userinfo is split out for login.
    ///   - password: the secret from `CredentialStore` (not carried in the URL).
    init?(remoteURL: String, password: String?) {
        guard let comps = URLComponents(string: remoteURL),
              let scheme = comps.scheme, let host = comps.host else { return nil }

        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host
        clean.port = comps.port
        clean.path = comps.path
        guard let base = clean.url else { return nil }

        self.baseURL = base
        self.username = comps.user
        self.password = password

        let config = URLSessionConfiguration.ephemeral   // in-memory cookie jar
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        self.urlSession = URLSession(configuration: config)
    }

    // MARK: - Public API

    /// GET `path` (relative to the repo base, e.g. `"ext/agent"`) with optional
    /// query items, logging in first if needed and retrying once on a 401.
    func get(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        if !loggedIn { try await login() }
        do {
            return try await rawGet(path, query: query)
        } catch RemoteError.notAuthenticated {
            // Cookie may have expired; re-login once and retry.
            loggedIn = false
            try await login()
            return try await rawGet(path, query: query)
        }
    }
    /// POST a form (relative to the repo base, e.g. `"edit"`) as the logged-in
    /// user, logging in first if needed and retrying once on a 401.
    func post(_ path: String, form: [String: String]) async throws -> Data {
        if !loggedIn { try await login() }
        do {
            return try await rawPost(path, form: form)
        } catch RemoteError.notAuthenticated {
            loggedIn = false
            try await login()
            return try await rawPost(path, form: form)
        }
    }

    /// GET that may wait a long time for its answer, such as Fossil's
    /// `/chat-poll` (RemoteWake), which answers only once something new is
    /// recorded or its own timeout passes. Sends a same-origin Referer
    /// (`<base>/<referer>`), which `/chat-poll` requires: without one Fossil
    /// answers with an error page.
    func longPoll(_ path: String, query: [URLQueryItem], referer: String,
                  timeout: TimeInterval) async throws -> Data {
        if !loggedIn { try await login() }
        guard var comps = URLComponents(url: url(for: path), resolvingAgainstBaseURL: false) else {
            throw RemoteError.badResponse
        }
        comps.queryItems = query
        guard let requestURL = comps.url else { throw RemoteError.badResponse }
        var req = URLRequest(url: requestURL, timeoutInterval: timeout)
        req.setValue(url(for: referer).absoluteString, forHTTPHeaderField: "Referer")
        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw RemoteError.badResponse }
        switch http.statusCode {
        case 200...299: return data
        case 401:
            loggedIn = false
            throw RemoteError.notAuthenticated
        default:        throw RemoteError.http(http.statusCode)
        }
    }

    /// What Fossil's own forum handler did with a post.
    enum ForumAnswer: Equatable {
        /// Saved; the hash prefix it redirected to (`/forumpost/PREFIX`).
        case posted(String)
        /// The server didn't save it, saying why in words.
        case refused(String)
        /// The parent post isn't one the server can reply to.
        case noParent
    }

    /// This login's effective forum rights on the server (/json/cap's
    /// permissionFlags, inherited capabilities included).
    struct ForumRights {
        /// Read (`o`): the post's bytes can be read back for its hash.
        let read: Bool
        let readForum: Bool
        let writeForum: Bool
        /// Fossil holds this login's posts for moderation (forum.c
        /// forum_need_moderation: no trusted posting, not a moderator).
        let moderated: Bool
    }

    func forumRights() async throws -> ForumRights? {
        let data = try await get("json/cap")
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let payload = object["payload"] as? [String: Any],
              let flags = payload["permissionFlags"] as? [String: Any],
              let read = flags["checkout"] as? Bool, let readForum = flags["readForum"] as? Bool,
              let writeForum = flags["writeForum"] as? Bool, let trusted = flags["writeTrustedForum"] as? Bool,
              let moderates = flags["moderateForum"] as? Bool else { return nil }
        return ForumRights(read: read, readForum: readForum, writeForum: writeForum, moderated: !(trusted || moderates))
    }

    /// Whether the server shows this login the forum post `hash`: its
    /// /forumpost page answers 200 rather than an error or the login page.
    /// Fossil's reply handler doesn't check that the parent can be read,
    /// so Stone does (the host API: "rights to read the parent").
    func showsForumPost(_ hash: String) async throws -> Bool {
        if !loggedIn { try await login() }
        let (_, response) = try await urlSession.data(for: URLRequest(url: url(for: "forumpost/\(hash)")), delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw RemoteError.badResponse }
        return http.statusCode == 200
    }

    /// Posts through the server's checked path, signed in as this login:
    /// Fossil's forume2 (a reply to `parent`) or forumnew (a thread named
    /// `title`), which apply forum write rights and moderation themselves
    /// (ocx_host_v1 forum_post, agreed with OCX in ollama forum 3038d455df).
    /// It reads the form's CSRF token first, as Fossil's cgi_csrf_safe(2)
    /// requires. `sending` is asked just before the POST goes out; when it
    /// answers false (the caller gave up waiting) nothing is sent.
    func forumPost(parent: String?, title: String?, text: String,
                   sending: @Sendable () -> Bool) async throws -> ForumAnswer {
        guard let username, !username.isEmpty, let password, !password.isEmpty else { throw RemoteError.noCredentials }
        if !loggedIn { try await login() }
        let form = parent.map { "forume2?fpid=\($0)&reply=1" } ?? "forumnew"
        guard let formURL = URL(string: baseURL.absoluteString + "/" + form) else { throw RemoteError.badResponse }
        let (page, shown) = try await urlSession.data(for: URLRequest(url: formURL), delegate: NoRedirect())
        guard let http = shown as? HTTPURLResponse else { throw RemoteError.badResponse }
        switch http.statusCode {
        case 200: break
        case 300...399:
            if (http.value(forHTTPHeaderField: "Location") ?? "").contains("/login") {
                return .refused("this login may not write in the server's forum")
            }
            throw RemoteError.http(http.statusCode)
        case 401:
            loggedIn = false
            throw RemoteError.notAuthenticated
        case 500 where parent != nil:
            // forume2's webpage_error: no such post, or not a forum post.
            return .noParent
        default: throw RemoteError.http(http.statusCode)
        }
        guard let token = Self.csrfToken(String(decoding: page, as: UTF8.self)) else {
            return parent == nil ? .refused("the server showed no forum form") : .noParent
        }
        var fields = ["csrf": token, "submit": "Submit", "content": text, "mimetype": "text/x-markdown"]
        if let parent {
            fields["fpid"] = parent
            fields["reply"] = "1"
        } else {
            fields["title"] = title ?? ""
        }
        var req = URLRequest(url: url(for: parent == nil ? "forumnew" : "forume2"))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(formURL.absoluteString, forHTTPHeaderField: "Referer")
        req.httpBody = formEncoded(fields)
        guard sending() else { throw CancellationError() }
        let (_, answer) = try await urlSession.data(for: req, delegate: NoRedirect())
        guard let done = answer as? HTTPURLResponse else { throw RemoteError.badResponse }
        let to = done.value(forHTTPHeaderField: "Location") ?? ""
        if (300...399).contains(done.statusCode), let mark = to.range(of: "/forumpost/") {
            let prefix = to[mark.upperBound...].prefix { $0.isHexDigit }.lowercased()
            if prefix.count >= 4 { return .posted(prefix) }
        }
        if to.contains("/login") { return .refused("this login may not write in the server's forum") }
        // Fossil's own other answers, the form shown again (a closed thread,
        // a refused token, 200) or its error page (500), saved nothing. Any
        // other status, such as a proxy's 502, may follow a saved post.
        if done.statusCode == 200 || done.statusCode == 500 {
            return .refused("the server answered with HTTP \(done.statusCode) and saved nothing")
        }
        throw RemoteError.http(done.statusCode)
    }

    /// The bytes of the artifact `name` (a hash or prefix) on the server, or
    /// nil when the server doesn't serve it (Fossil redirects).
    func artifact(_ name: String) async throws -> Data? {
        if !loggedIn { try await login() }
        let (data, response) = try await urlSession.data(for: URLRequest(url: url(for: "raw/\(name)")), delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw RemoteError.badResponse }
        switch http.statusCode {
        case 200...299: return data
        case 300...399: return nil
        case 401:
            loggedIn = false
            throw RemoteError.notAuthenticated
        default: throw RemoteError.http(http.statusCode)
        }
    }

    /// The CSRF token in a Fossil form (login_insert_csrf_secret): the last
    /// one on the page, after any post text quoted above the form.
    static func csrfToken(_ html: String) -> String? {
        guard let mark = html.range(of: "name=\"csrf\" value=\"", options: .backwards) else { return nil }
        let token = html[mark.upperBound...].prefix { $0 != "\"" }
        return token.isEmpty ? nil : String(token)
    }

    /// Hands a redirect back as the answer instead of following it.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }
    /// Makes the next request log in again, for an answer that says the
    /// cookie is no longer accepted without saying so with a 401 (Fossil's
    /// `/chat-poll` answers 200 with an error row).
    func forgetLogin() {
        loggedIn = false
    }

    func sessionCookie() async throws -> HTTPCookie {
        if !loggedIn { try await login() }
        guard let cookie = urlSession.configuration.httpCookieStorage?
            .cookies(for: baseURL)?
            .first(where: { $0.name.hasPrefix("fossil-") }) else {
            throw RemoteError.notAuthenticated
        }
        return cookie
    }

    // MARK: - Login

    /// POST `u`/`p` to `<base>/login`. Named-user login needs no CSRF token and
    /// no captcha (that path is anonymous-only in Fossil's login.c). Success sets
    /// a `fossil-*` cookie and redirects; failure is HTTP 401.
    private func login() async throws {
        guard let username, !username.isEmpty,
              let password, !password.isEmpty else { throw RemoteError.noCredentials }

        var req = URLRequest(url: url(for: "login"))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncoded(["u": username, "p": password])

        let (_, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw RemoteError.badResponse }
        if http.statusCode == 401 { throw RemoteError.notAuthenticated }

        let hasCookie = urlSession.configuration.httpCookieStorage?
            .cookies(for: baseURL)?
            .contains { $0.name.hasPrefix("fossil-") } ?? false
        guard hasCookie else { throw RemoteError.notAuthenticated }
        loggedIn = true
    }

    // MARK: - Helpers

    private func rawGet(_ path: String, query: [URLQueryItem]) async throws -> Data {
        // Both of these CAN legitimately return nil -- URLComponents.url
        // fails to re-serialize if a query item's value contains characters
        // it can't safely encode, which used to be a force-unwrap crash
        // (ticket 9626caf291, "Crash opening session": every GET the
        // Sessions/thread UI makes -- session list, thread posts, the SSE
        // URL mint -- funnels through exactly this function). Treat it the
        // same as any other malformed-request case rather than trapping.
        guard var comps = URLComponents(url: url(for: path), resolvingAgainstBaseURL: false) else {
            throw RemoteError.badResponse
        }
        if !query.isEmpty { comps.queryItems = query }
        guard let requestURL = comps.url else { throw RemoteError.badResponse }
        let (data, response) = try await urlSession.data(from: requestURL)
        guard let http = response as? HTTPURLResponse else { throw RemoteError.badResponse }
        switch http.statusCode {
        case 200...299: return data
        case 401:       throw RemoteError.notAuthenticated
        default:        throw RemoteError.http(http.statusCode)
        }
    }

    private func rawPost(_ path: String, form: [String: String]) async throws -> Data {
        var req = URLRequest(url: url(for: path))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // Fossil's cgi_same_origin() (src/cgi.c) rejects any POST with no
        // Referer, or one that doesn't prefix-match the repo's configured
        // base URL, before it even looks at the CSRF token -- silently, by
        // just redisplaying the form with HTTP 200 rather than an error. A
        // Referer here is required for forum replies (and any other
        // cgi_csrf_safe()-gated POST) to actually take effect.
        req.setValue(baseURL.absoluteString, forHTTPHeaderField: "Referer")
        req.httpBody = formEncoded(form)
        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw RemoteError.badResponse }
        switch http.statusCode {
        case 200...299: return data
        case 401:       throw RemoteError.notAuthenticated
        default:        throw RemoteError.http(http.statusCode)
        }
    }

    private func url(for path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    private func formEncoded(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = fields.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}
