import Foundation

/// One answer from Fossil's `/chat-poll`, the long-poll that OCX's layers
/// design uses to wake listeners (ollama wiki "Layers design", section 4).
/// With the repository's `chat-timeline-user` setting on, every timeline
/// event (check-in, forum post, ticket change, tag, wiki edit, local or
/// arriving by sync) adds a chat row, and a request waiting on
/// `/chat-poll?name=N` is answered with every row newer than N. Checked
/// against Fossil 2.27 on Linux, 2026-10-25: see docs/chat-poll-wake.md.
struct ChatPollAnswer: Equatable {
    /// The largest `msgid` in the answer; nil when it held no rows (the
    /// server's chat-poll-timeout passed with nothing new).
    let lastID: Int?
    let rows: Int
    /// Fossil answers 200 with one row marked `isError` when the login lacks
    /// the chat capability (C) or its cookie has expired.
    let isError: Bool
    /// Every row as sent: a session's steps among them.
    var lines: [ChatLine] = []
    /// Every live row as written, for ChatCache: no deleted rows and no
    /// deletion records.
    var raw: [CachedChatLine] = []
    /// The ids deletion records remove (a row's `mdel`).
    var deleted: [Int] = []

    static func parse(_ data: Data) -> ChatPollAnswer? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msgs = object["msgs"] as? [[String: Any]] else { return nil }
        if msgs.contains(where: { ($0["isError"] as? Bool) == true }) {
            return ChatPollAnswer(lastID: nil, rows: 0, isError: true)
        }
        let ids = msgs.compactMap { $0["msgid"] as? Int }
        let lines = msgs.compactMap { msg -> ChatLine? in
            guard let login = msg["xfrom"] as? String, let text = msg["xmsg"] as? String,
                  let mtime = msg["mtime"] as? String else { return nil }
            var line = ChatLine.parse(login: login, text: text, mtime: mtime)
            line?.id = msg["msgid"] as? Int
            return line
        }
        var raw: [CachedChatLine] = []
        var deleted: [Int] = []
        for msg in msgs {
            guard let id = msg["msgid"] as? Int else { continue }
            if let gone = msg["mdel"] as? Int, gone != 0 { deleted.append(gone); continue }
            // Lines with attachments aren't chat_read's.
            if let size = msg["fsize"] as? Int, size > 0 { continue }
            // A deletion notice without `mdel` (Fossil's before= pages
            // send it as 0) still has empty text and no file; Fossil
            // sends no other line without text.
            guard let from = msg["xfrom"] as? String, let text = msg["xmsg"] as? String, !text.isEmpty,
                  let time = msg["mtime"] as? String else { continue }
            raw.append(CachedChatLine(id: id, time: time, from: from, text: text))
        }
        return ChatPollAnswer(lastID: ids.max(), rows: msgs.count, isError: false, lines: lines,
                              raw: raw, deleted: deleted)
    }
}

/// One line of a repository's chat. A session's steps are lines it sends
/// there while it works, one per tool it uses (ocx-console's tools/steps:
/// "Reading src/main.cr", "Editing ..."). Chat isn't synced, so they are
/// read from the server: its recent history when a conversation opens
/// (SessionSteps.load), then live while RemoteWake follows the repository.
struct ChatLine: Equatable {
    let login: String
    let text: String
    let date: Date
    /// The server's msgid, when known.
    var id: Int?

    /// `text` is the message as sent (chat-poll's `raw`); `mtime` is
    /// chat-poll's "YYYY-MM-DDTHH:MM:SSZ".
    static func parse(login: String, text: String, mtime: String) -> ChatLine? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty, !line.isEmpty, let date = ISO8601DateFormatter().date(from: mtime) else { return nil }
        return ChatLine(login: login, text: line, date: date)
    }
}

/// Each repository's chat lines, for the conversation whose session sent
/// them: each turn's steps show in line, under the post that started it.
/// Filled from the server's recent history when a conversation opens
/// (`load`), and live while RemoteWake follows the repository.
@MainActor
final class SessionSteps: ObservableObject {
    static let shared = SessionSteps()

    /// Internal for tests; the app uses `shared`.
    init() {}

    @Published private(set) var lines: [UUID: [ChatLine]] = [:]

    /// How much history `load` asks for, and how many lines are kept per
    /// repository.
    static let kept = 300

    func record(_ new: [ChatLine], repo: UUID) {
        var merged = lines[repo] ?? []
        let known = Set(merged.compactMap(\.id))
        merged += new.filter { line in line.id.map { !known.contains($0) } ?? true }
        merged.sort { $0.date < $1.date }
        let kept = Array(merged.suffix(Self.kept))
        if kept != lines[repo] { lines[repo] = kept }
    }

    /// Reads `repo`'s newest chat lines from its server (Fossil's
    /// `/chat-poll?name=-N`, answered at once), so steps from before the
    /// app opened show too. Quietly does nothing offline or without a
    /// saved password: the posts don't depend on it.
    func load(_ repo: Repo) async {
        guard NetworkStatus.shared.online, let remote = repo.remoteURL,
              let password = CredentialStore.password(for: repo.id),
              let session = RemoteSession(remoteURL: remote, password: password),
              let data = try? await session.longPoll(
                  "chat-poll",
                  query: [URLQueryItem(name: "name", value: String(-Self.kept)),
                          URLQueryItem(name: "raw", value: "1")],
                  referer: "chat", timeout: 20),
              let answer = ChatPollAnswer.parse(data), !answer.isError else { return }
        record(answer.lines, repo: repo.id)
    }

    /// The lines `login` sent to `repo`'s chat after `after` and before
    /// `before`: one turn's steps, oldest first.
    func steps(repo: UUID, login: String, after: Date, before: Date) -> [ChatLine] {
        (lines[repo] ?? []).filter { line in
            line.date > after && line.date < before
                && line.login.caseInsensitiveCompare(login) == .orderedSame
        }
    }
}

/// One chat line as its server wrote it, for an app's chat_read.
struct CachedChatLine: Equatable {
    let id: Int
    /// chat-poll's "YYYY-MM-DDTHH:MM:SSZ", as sent.
    let time: String
    let from: String
    /// As written (raw=1), untrimmed.
    let text: String
}

/// The recent chat lines of each repository, as written, so an app's
/// chat_read answers from the phone and never waits on the network (the
/// maintainer's choice B, ocx-console forum 127159f426, of Stone's design,
/// stone forum 127147a55f). RemoteWake fills it while it follows a
/// repository; opening an app seeds its repository's lines and has it
/// followed while the app is open, Automatic Sync on or off. Each
/// repository's lines are bound to the remote they came from (server and
/// login): a changed remote starts it over. Locked, not an actor, because
/// an app's run reads it synchronously off the main thread.
final class ChatCache: @unchecked Sendable {
    static let shared = ChatCache()

    /// Lines kept per repository, and how many a seed asks for.
    static let kept = 500

    /// One repository's view, for one binding.
    struct Entry: Equatable {
        /// The remote as saved: server base URL with its repository mount,
        /// and login (never a password).
        var remote: String
        /// The repository's full Fossil project code, once an app bound it.
        var code: String?
        /// Changes whenever the view is dropped (new binding, known
        /// revocation, Fossil's error row): an answer to a request sent
        /// under another generation is discarded.
        var generation: Int
        /// Lines ascending by id, without deleted lines, deletion notices
        /// or lines with attachments.
        var lines: [CachedChatLine] = []
        /// The newest `kept` rows were read for this generation: the view
        /// is ready.
        var seeded = false
        /// Older server history may exist below the first line.
        var trimmed = true
        /// When the server last answered for this view, changed or not.
        var currentAt: Date?
        /// The newest msgid seen, deletion notices included.
        var lastID: Int?
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var generations = 0
    private var open: [UUID: Int] = [:]
    private var watchChanged: (token: UUID, handler: @Sendable () -> Void)?

    /// Internal for tests; the app uses `shared`.
    init() {}

    func entry(_ repo: UUID) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[repo]
    }

    /// The generation a request for `repo` is sent under, to hand back
    /// to `record` with its answer.
    func generation(_ repo: UUID) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return entries[repo]?.generation
    }

    /// The repositories an open app is using.
    var watched: Set<UUID> {
        lock.lock(); defer { lock.unlock() }
        return Set(open.keys)
    }

    /// ForegroundSync's wake loop, told when an app opens or closes.
    /// `stop` clears it only for the loop that set it.
    func onWatchChange(_ token: UUID, _ handler: @escaping @Sendable () -> Void) {
        lock.lock(); watchChanged = (token, handler); lock.unlock()
    }

    func stopWatchChange(_ token: UUID) {
        lock.lock(); defer { lock.unlock() }
        if watchChanged?.token == token { watchChanged = nil }
    }

    /// A fresh view: callers hold the lock.
    private func fresh(remote: String, code: String?) -> Entry {
        generations += 1
        return Entry(remote: remote, code: code, generation: generations)
    }

    /// Makes `remote` (and `code`, when given) `repo`'s binding. A
    /// different binding drops the old view; answers to requests sent for
    /// it are discarded when they arrive. Without `code` the repository's
    /// known code stays: it belongs to the clone, not the remote.
    func bind(_ repo: UUID, remote: String, code: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        let old = entries[repo]
        if var entry = old, entry.remote == remote, code == nil || entry.code == nil || entry.code == code {
            if let code { entry.code = code }
            entries[repo] = entry
        } else {
            entries[repo] = fresh(remote: remote, code: code ?? old?.code)
        }
    }

    /// Drops `repo`'s view after a known revocation of Chat.
    func invalidate(_ repo: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard let old = entries[repo] else { return }
        entries[repo] = fresh(remote: old.remote, code: old.code)
    }

    /// An app opened on `repo` (project code `code`): bind it, follow it
    /// from now on, and load its view.
    func appOpened(_ repo: Repo, code: String) async {
        guard let remote = repo.remoteURL else { return }
        bind(repo.id, remote: remote, code: code)
        lock.lock()
        open[repo.id, default: 0] += 1
        let handler = watchChanged?.handler
        lock.unlock()
        handler?()
        await seed(repo)
    }

    func appClosed(_ repo: UUID) {
        lock.lock()
        let left = (open[repo] ?? 1) - 1
        open[repo] = left > 0 ? left : nil
        let handler = watchChanged?.handler
        lock.unlock()
        if left <= 0 { handler?() }
    }

    /// Loads the view: the newest `kept` rows, answered at once even when
    /// the chat is empty (`before=` with Fossil's largest id; `name=-N`
    /// would wait on an empty chat). Offline or without a saved login the
    /// view stays unready.
    func seed(_ repo: Repo) async {
        guard let remote = repo.remoteURL, let generation = generation(repo.id),
              let password = CredentialStore.password(for: repo.id),
              let session = RemoteSession(remoteURL: remote, password: password),
              let data = try? await session.longPoll(
                  "chat-poll",
                  query: [URLQueryItem(name: "before", value: String(Int32.max)),
                          URLQueryItem(name: "n", value: String(Self.kept)),
                          URLQueryItem(name: "raw", value: "1")],
                  referer: "chat", timeout: 20),
              let answer = ChatPollAnswer.parse(data) else { return }
        record(answer, repo: repo.id, remote: remote, generation: generation, seed: true)
    }

    /// Takes one /chat-poll answer for `repo`, to a request sent through
    /// `remote` under `generation`; any other answer is discarded.
    /// Fossil's error row (no Chat, or an expired cookie) drops the view.
    func record(_ answer: ChatPollAnswer, repo: UUID, remote: String, generation: Int,
                seed: Bool = false, at now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[repo], entry.remote == remote, entry.generation == generation else { return }
        if answer.isError {
            entries[repo] = fresh(remote: entry.remote, code: entry.code)
            return
        }
        var byID = Dictionary(entry.lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if seed {
            // The seed is the newest window, whole: keep only what is in
            // it or newer, so the view has no hole where the repository
            // went unfollowed.
            let floor = answer.raw.map(\.id).min() ?? answer.lastID.map { $0 + 1 } ?? Int.max
            byID = byID.filter { $0.key >= floor }
            entry.seeded = true
            // Fossil's LIMIT counts every row; fewer than asked for means
            // the server has nothing older.
            entry.trimmed = answer.rows >= Self.kept
        }
        for line in answer.raw { byID[line.id] = line }
        for id in answer.deleted { byID[id] = nil }
        var lines = byID.values.sorted { $0.id < $1.id }
        if lines.count > Self.kept {
            lines.removeFirst(lines.count - Self.kept)
            entry.trimmed = true
        }
        entry.lines = lines
        entry.currentAt = now
        if let id = answer.lastID { entry.lastID = max(entry.lastID ?? id, id) }
        entries[repo] = entry
    }

    /// Where RemoteWake should start following `repo` through `remote`:
    /// after the newest row already here, so nothing between is missed.
    func lastID(_ repo: UUID, remote: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[repo], entry.remote == remote else { return nil }
        return entry.lastID
    }

    /// chat_read's page from `entry`: up to `n` newest lines below
    /// `before`, ascending, and whether the page reaches past what the
    /// view accounts for (ollama docs/wasm-host.md#chat_read at
    /// c6dd160581).
    static func page(_ entry: Entry, n: Int, before: Int64?) -> (lines: [CachedChatLine], truncated: Bool) {
        let below = before.map { b in entry.lines.filter { Int64($0.id) < b } } ?? entry.lines
        let lines = Array(below.suffix(n))
        return (lines, lines.count < n && entry.trimmed)
    }
}

/// Keeps one `/chat-poll` request waiting per repository and calls `onWake`
/// when the server records something new, so the foreground sync happens
/// within seconds instead of at the next Automatic Sync interval. It only
/// wakes: the sync itself is the usual RepoStore.sync, and the interval loop
/// stays as the fallback for a server or login where this can't work.
enum RemoteWake {
    /// Longer than any chat-poll-timeout a server is likely to set (Fossil's
    /// default is 420 s; OCX's design suggests 60 s), so the server, not
    /// URLSession, ends a quiet wait.
    static let requestTimeout: TimeInterval = 480

    /// At most one wake sync per repo this often. Events that arrive in
    /// between are taken by the next one, so a repo where agents commit
    /// and post every few seconds syncs twice a minute, not continuously.
    static let minimumGap: TimeInterval = 30

    /// A first answer slower than this waited for a new event; a quicker
    /// one is the newest row the server already had.
    static let waited: TimeInterval = 2

    /// Follows `repo` until the task is cancelled. Returns early, leaving
    /// the repo to the interval loop, when it has no remote or saved
    /// password, or when the server keeps answering with an error (no chat
    /// capability, or chat-timeline-user not set so nothing ever arrives
    /// but chat itself).
    static func follow(_ repo: Repo, onWake: @escaping @Sendable () async -> Void) async {
        guard let remote = repo.remoteURL,
              let password = CredentialStore.password(for: repo.id),
              let session = RemoteSession(remoteURL: remote, password: password) else { return }

        // -1 asks for the newest row alone, answered at once when the chat
        // table has one: a starting point without the whole history. That
        // answer is old news and wakes nothing; only when the table was
        // empty does it wait, and then its row is new.
        ChatCache.shared.bind(repo.id, remote: remote)
        // An open app's repository is followed from the end of a loaded
        // view, never from -1 beside a seed in flight, which could miss
        // rows that land between the two.
        if ChatCache.shared.watched.contains(repo.id), ChatCache.shared.lastID(repo.id, remote: remote) == nil {
            await ChatCache.shared.seed(repo)
        }
        // A view loaded from an empty chat has no row to start after:
        // 0 asks for every row, so none that lands before the first
        // request is missed.
        let loadedEmpty = ChatCache.shared.entry(repo.id).map { $0.remote == remote && $0.seeded } ?? false
        var last = ChatCache.shared.lastID(repo.id, remote: remote) ?? (loadedEmpty ? 0 : -1)
        var errorAnswers = 0
        var failures = 0
        var lastWake = Date.distantPast
        while !Task.isCancelled {
            do {
                let asked = Date()
                let generation = ChatCache.shared.generation(repo.id)
                let data = try await session.longPoll(
                    "chat-poll",
                    // raw: each row's text as sent, for a session's steps.
                    query: [URLQueryItem(name: "name", value: String(last)),
                            URLQueryItem(name: "raw", value: "1")],
                    referer: "chat",
                    timeout: requestTimeout)
                guard let answer = ChatPollAnswer.parse(data) else { throw RemoteSession.RemoteError.badResponse }
                failures = 0
                if let generation {
                    ChatCache.shared.record(answer, repo: repo.id, remote: remote, generation: generation)
                }
                if answer.isError {
                    // Once for an expired cookie; twice means the login
                    // lacks C, which no retry will change.
                    errorAnswers += 1
                    if errorAnswers >= 2 { return }
                    await session.forgetLogin()
                    continue
                }
                errorAnswers = 0
                // An open app's view not yet loaded (offline when it
                // opened, or dropped by an error row before a re-login):
                // load it now the server answers.
                if ChatCache.shared.watched.contains(repo.id), ChatCache.shared.entry(repo.id)?.seeded != true {
                    await ChatCache.shared.seed(repo)
                }
                let first = last < 0
                if let id = answer.lastID { last = id }
                if !first, !answer.lines.isEmpty {
                    await SessionSteps.shared.record(answer.lines, repo: repo.id)
                }
                guard answer.rows > 0, !first || Date().timeIntervalSince(asked) >= waited else { continue }
                let sinceLast = Date().timeIntervalSince(lastWake)
                if sinceLast < minimumGap {
                    try? await Task.sleep(for: .seconds(minimumGap - sinceLast))
                    if Task.isCancelled { return }
                }
                lastWake = Date()
                await onWake()
            } catch {
                if Task.isCancelled { return }
                // Offline, a dropped connection, a server restart: back off
                // up to five minutes, then wait again from the same row, so
                // nothing recorded meanwhile is missed.
                failures += 1
                try? await Task.sleep(for: .seconds(min(15 * failures, 300)))
            }
        }
    }
}

/// The foreground's automatic syncs: Automatic Sync's timer, and a wake per
/// repo (RemoteWake). StoneApp starts them when the app becomes active and
/// stops them when it goes to the background, whatever screen is showing.
/// (They used to run in the home list's `.task`, which SwiftUI cancels when
/// a repo or conversation is pushed on top. Coming back restarted the
/// timer's wait, so the timer seldom fired, and every wake started over.)
/// Background syncs are BackgroundSyncScheduler's; `isSyncingAll` keeps the
/// two from running a Sync All at once.
@MainActor
final class ForegroundSync {
    static let shared = ForegroundSync()

    private var timer: Task<Void, Never>?
    private var wakes: Task<Void, Never>?
    private var returns: Task<Void, Never>?

    func start(store: RepoStore) {
        guard timer == nil else { return }
        timer = Task { await Self.runTimer(store: store) }
        wakes = Task { await Self.runWakes(store: store) }
        returns = Task { await Self.runReturns(store: store) }
    }

    func stop() {
        timer?.cancel()
        wakes?.cancel()
        returns?.cancel()
        timer = nil
        wakes = nil
        returns = nil
    }

    /// Whether Automatic Sync is on, and not held back by Low Power Mode.
    /// Read from UserDefaults each time, so a change in Settings counts at
    /// once.
    private static var allowed: Bool {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: SettingsView.autoSyncEnabledKey) as? Bool ?? false
        let skipsLowPower = defaults.object(forKey: SettingsView.autoSyncSkipsLowPowerKey) as? Bool ?? true
        return enabled && !(skipsLowPower && ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// A Sync All every Automatic Sync interval, per the maintainer's
    /// request for a programmable interval with a Low Power Mode opt-out.
    private static func runTimer(store: RepoStore) async {
        while !Task.isCancelled {
            let minutes = UserDefaults.standard.object(forKey: SettingsView.autoSyncIntervalKey) as? Int
                ?? SettingsView.defaultAutoSyncIntervalMinutes
            try? await Task.sleep(for: .seconds(max(minutes, 1) * 60))
            guard !Task.isCancelled, allowed else { continue }
            guard !store.isSyncingAll, store.repos.contains(where: { $0.remoteURL != nil }) else { continue }
            await store.syncAll(trigger: .timer)
            // Same post-sync scan/notify step a background task runs.
            await BackgroundSyncScheduler.scanAndNotify(store: store, receivedCounts: store.lastSyncReceivedCounts)
        }
    }

    /// A Sync All each time the network comes back, so what was saved
    /// offline goes out and what arrived meanwhile comes in without waiting
    /// for the timer. Not held by the Automatic Sync setting: the maintainer
    /// asked that Stone sync when the network returns (ocx-console forum
    /// 653b82196c), and one sync is what a reply sent offline promises.
    private static func runReturns(store: RepoStore) async {
        var was = NetworkStatus.shared.online
        for await online in NetworkStatus.shared.$online.values {
            defer { was = online }
            guard online, !was else { continue }
            guard !store.isSyncingAll, store.repos.contains(where: { $0.remoteURL != nil }) else { continue }
            await store.syncAll(trigger: .networkReturned)
            await BackgroundSyncScheduler.scanAndNotify(store: store, receivedCounts: store.lastSyncReceivedCounts)
        }
    }

    /// One RemoteWake per repo with a remote while Automatic Sync is
    /// allowed, and for the repository of an open app whatever the setting
    /// (ChatCache: its chat_read answers from what this follows). The set
    /// of repos and the settings are read again every minute, and at once
    /// when an app opens or closes.
    private static func runWakes(store: RepoStore) async {
        /// Followers that returned: no remote or password, or a server
        /// that kept answering with an error row (no Chat).
        final class Ended: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: Set<UUID> = []
            func add(_ id: UUID) { lock.lock(); ids.insert(id); lock.unlock() }
            func take(_ id: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.remove(id) != nil }
            /// An app opened or closed since the loop last looked; kept
            /// apart from the stream, whose one-slot buffer a tick can
            /// overwrite.
            private var appChanged = true
            func markApp() { lock.lock(); appChanged = true; lock.unlock() }
            func takeApp() -> Bool { lock.lock(); defer { lock.unlock() }; let was = appChanged; appChanged = false; return was }
        }
        let ended = Ended()
        var following: [UUID: (remote: String, task: Task<Void, Never>)] = [:]
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        ChatCache.shared.onWatchChange(token) {
            ended.markApp()
            continuation.yield()
        }
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                continuation.yield()
            }
        }
        defer {
            following.values.forEach { $0.task.cancel() }
            ticker.cancel()
            ChatCache.shared.stopWatchChange(token)
            continuation.finish()
        }
        var iterator = changes.makeAsyncIterator()
        while !Task.isCancelled {
            let appChanged = ended.takeApp()
            let watched = ChatCache.shared.watched
            let wanted = store.repos.filter { $0.remoteURL != nil && (allowed || watched.contains($0.id)) }
            // A repo whose remote changed is followed again through the new
            // one. One whose follower ended is tried again only when an app
            // opens, not every minute: a login without Chat isn't retried
            // in a loop.
            let wantedRemotes = Dictionary(wanted.map { ($0.id, $0.remoteURL ?? "") }, uniquingKeysWith: { a, _ in a })
            for (id, follower) in following where wantedRemotes[id] != follower.remote
                || (appChanged && watched.contains(id) && ended.take(id)) {
                follower.task.cancel()
                following[id] = nil
            }
            for repo in wanted where following[repo.id] == nil {
                let id = repo.id
                _ = ended.take(id)
                following[id] = (repo.remoteURL ?? "", Task {
                    await RemoteWake.follow(repo) { await wakeSync(id, store: store) }
                    if !Task.isCancelled { ended.add(id) }
                })
            }
            if await iterator.next() == nil { return }
        }
    }

    /// One repo's sync after its server woke us: skipped while a Sync All
    /// runs, which covers it.
    private static func wakeSync(_ id: UUID, store: RepoStore) async {
        guard !store.isSyncingAll, let repo = store.repos.first(where: { $0.id == id }) else { return }
        guard let output = try? await store.sync(repo, trigger: .wake) else { return }
        let received = RepoStore.parseArtifactCounts(output)?.received ?? 0
        await BackgroundSyncScheduler.scanAndNotify(store: store, receivedCounts: [repo.id: received])
    }
}
