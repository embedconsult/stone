import Foundation

/// Outcome of one sync of one repository, whatever started it.
enum RepoSyncStatus: Equatable {
    /// A nonzero exit code only means the round-trip completed -- it does
    /// NOT mean anything was pushed. Carrying the real counts (see
    /// RepoStore.parseArtifactCounts) is what lets the UI show that, rather
    /// than a bare checkmark implying "your write went out."
    case success(sent: Int, received: Int)
    /// Ground truth (ticket 94ea2161f5): a stale/rotated remote password
    /// can make `fossil sync` exit 0 with a plausible-looking "sent"
    /// count while the server silently refused the actual content push --
    /// see RepoStore.detectAuthFailure. This is deliberately its own case,
    /// not folded into .failure, so the UI can make it visually distinct
    /// from both "it worked" and "the command errored."
    case authFailed(String)
    /// Ground truth (ticket f0c612c027): a LOCAL failure inside this
    /// phone's own SQLite -- e.g. `SQLITE_AUTH(23): not authorized in
    /// "DELETE FROM unsent"` from a crossed-wires authorizer -- is not the
    /// server refusing anything. Kept distinct from `.authFailed` so the UI
    /// never tells the maintainer "the server said X" about a failure the
    /// server never saw. See RepoStore.detectLocalSQLiteFailure.
    case localFailure(String)
    case failure(String)
}

/// What started a sync, shown with its results.
enum SyncTrigger: String, Equatable {
    case syncButton = "the repo screen's Sync button"
    case syncAll = "Sync All"
    case timer = "Automatic Sync's timer"
    case wake = "the server, on a new event"
    case background = "a background task"
    case conversation = "a conversation"
    case networkReturned = "the network coming back"
    case notification = "opening a notification"
    case verify = "Verify This Build"
    case podcasts = "Podcasts"
    case appPost = "an app's post"
}

/// A repository's most recent finished sync, whatever started it: Sync All,
/// the repo screen's Sync, the Automatic Sync timer, a server's wake
/// (RemoteWake) or a background task. Shown by the repo's status icon, and
/// in full when the icon is tapped (SyncResultView).
struct RepoSyncRecord: Equatable {
    let status: RepoSyncStatus
    let trigger: SyncTrigger
    let finishedAt: Date
    /// Fossil's output for that sync, with Stone's phase timings appended.
    let log: String
    /// The repo was read-only for this login (Repo.readOnly): it pulled.
    var readOnly = false
}

/// Owns the set of repositories: where their files live, their metadata, and
/// the high-level operations (create, clone, sync, delete).
///
/// It coordinates the other components but performs no Fossil work itself —
/// that is delegated to `FossilEngine`, with secrets via `CredentialStore`.
@MainActor
final class RepoStore: ObservableObject {
    /// One store for the app's whole lifetime, so the background-sync task
    /// handlers (BackgroundSyncScheduler, registered at launch before any
    /// SwiftUI view exists to hand them a `@StateObject` reference) and the
    /// foreground UI operate on the exact same in-memory repo list rather
    /// than two independently-loaded copies drifting apart. `StoneApp`'s
    /// `@StateObject` is seeded from this same instance.
    static let shared = RepoStore()

    @Published private(set) var repos: [Repo] = []
    @Published var lastSyncLog: String = ""

    /// Each repo's most recent finished sync, keyed by repo id. Recorded by
    /// `sync(_:)` itself, so every path that syncs a repo updates it.
    @Published private(set) var syncRecords: [UUID: RepoSyncRecord] = [:]
    /// Repos with a sync in progress right now.
    @Published private(set) var syncingRepos: Set<UUID> = []
    /// Repos where an app posted while a sync was running: that sync read
    /// its pending posts before it began, so one more follows it.
    private var appPostWaiting: Set<UUID> = []
    @Published private(set) var isSyncingAll = false

    /// Per-repo "Artifacts received" tally from the most recent `syncAll()`
    /// run -- every repo `sync(_:)` touches merges its count in here, and
    /// `syncAll()` resets this to `[:]` right before its loop so, once the
    /// loop finishes, it reflects exactly that run and nothing older. Read
    /// by `BackgroundSyncScheduler.scanAndNotify` (via `RepoListView`/
    /// `BackgroundSyncScheduler.runOnce`, both of which call `syncAll()`
    /// immediately before reading it) to skip the maintainer-request scan
    /// for repos that couldn't possibly have anything new this round
    /// (ticket d4d02c604f). A single-repo sync (`RepoWebView.runSync`) does
    /// NOT use this property -- it builds its own one-entry
    /// `[repo.id: received]` map instead, so an unrelated repo's tally from
    /// some earlier `syncAll()` can never leak into that decision.
    @Published private(set) var lastSyncReceivedCounts: [UUID: Int] = [:]

    /// Clears `lastSyncReceivedCounts` -- called at the start of `syncAll()`
    /// so a leftover count from an earlier run doesn't survive into this
    /// one for a repo that, say, gets skipped this time (no remote).
    private func resetReceivedTally() {
        lastSyncReceivedCounts = [:]
    }

    private let engine = FossilEngine.shared
    private let fileManager = FileManager.default
    private var loggedFaults: Set<String> = []
    /// Repositories whose last sync pulled from the standby server because
    /// the main one couldn't be reached: nothing from this phone was sent.
    private var standbyUsed: Set<UUID> = []

    init() {
        load()
    }

    // MARK: - Locations

    /// Directory holding every `.fossil` file plus the metadata index.
    private var repositoriesDir: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory,
                                    in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Repositories", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var indexURL: URL {
        repositoriesDir.appendingPathComponent("index.json")
    }

    /// Absolute location of a repository's `.fossil` database file.
    func fileURL(for repo: Repo) -> URL {
        repositoriesDir.appendingPathComponent(repo.fileName)
    }

    // MARK: - Persistence of the metadata index

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([Repo].self, from: data)
        else { return }
        repos = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(repos) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    // MARK: - Operations

    /// Create a brand-new empty repository.
    func createRepo(named name: String) async throws {
        let fileName = Self.fileName(for: name)
        let path = repositoriesDir.appendingPathComponent(fileName).path
        let result = await engine.run(["init", path])
        guard result.succeeded else { throw StoreError.fossil(result.output) }
        var repo = Repo(name: name, fileName: fileName)
        repo.remoteURL = nil
        repos.append(repo)
        save()
    }

    /// Clone a remote repository into a new local `.fossil` file.
    func cloneRepo(named name: String, remoteURL: String, password: String?) async throws {
        let fileName = Self.fileName(for: name)
        let path = repositoriesDir.appendingPathComponent(fileName).path
        let id = UUID()
        let authURL = try Self.urlWithPassword(remoteURL, password: password)
        let result = await engine.run(["clone", authURL, path])
        Self.logStall("clone \(name)", result)
        guard result.succeeded else { throw StoreError.fossil(result.output) }
        await disableLocalauthSetting(at: path)
        await pullTicketConfig(authURL: authURL, path: path)
        await pullSkinConfig(authURL: authURL, path: path)
        if let password, !password.isEmpty {
            CredentialStore.setPassword(password, for: id)
        }
        // Both pulls just ran above, so record them now -- otherwise this
        // repo's very first real `sync()` would see `nil` timestamps and
        // immediately consider both "due", pulling a second time for no
        // reason seconds after the clone already fetched them fresh.
        let now = Date()
        repos.append(Repo(id: id, name: name, fileName: fileName, remoteURL: remoteURL,
                           lastTicketConfigPullAt: now, lastSkinPullAt: now))
        save()
    }

    /// Force this clone's own "localauth" repository setting to off.
    ///
    /// Verified against Fossil's real source (vendor/fossil-src-2.26): the
    /// embedded local server's `--localauth` flag only grants full Setup
    /// capability to loopback connections (src/login.c
    /// login_check_credentials()) when THIS repository's own "localauth"
    /// setting reads 0/off (src/db.c's documented condition 1 of 4).
    /// Fossil's own default is already off, but nothing else in Stone ever
    /// set it explicitly, so a clone that somehow inherited or was given a
    /// non-default value would silently defeat the whole --localauth
    /// mechanism for local writes (forum posts, wiki edits, etc.) -- this
    /// makes the value unconditional rather than assumed.
    ///
    /// NOTE (ticket 94ea2161f5): this was originally written chasing a
    /// moderation-queue theory for that ticket's "edit never synced"
    /// report. The actual root cause there turned out to be a stale/
    /// rotated remote password (see RepoStore.detectAuthFailure) --
    /// unrelated to --localauth or local capability entirely. This fix is
    /// kept anyway: it is still a real, independently-correct hardening
    /// measure for the local-server capability grant, just not what closed
    /// that specific ticket. Best-effort: a failure here doesn't block the
    /// clone, since browsing/most local writes don't depend on it.
    func disableLocalauthSetting(at path: String) async {
        _ = await engine.run(["settings", "localauth", "off", "-R", path])
    }

    /// Minimum time between proactive (not error-triggered) `configuration
    /// pull` refreshes of either ticket config or skin, per repo (ticket
    /// d4d02c604f). A wall-clock cap rather than comparing against the
    /// remote's actual config hash: learning the remote's current hash
    /// needs its own round trip to the server, which costs as much as just
    /// doing the pull -- there is no cheaper "is it stale" check available,
    /// so capping how often we bother asking is what actually saves time.
    nonisolated static let configPullMinInterval: TimeInterval = 24 * 60 * 60

    /// Whether it has been long enough since `lastPullAt` (or it has never
    /// happened) to allow another proactive `configuration pull`.
    nonisolated static func isConfigPullDue(lastPullAt: Date?, now: Date = Date()) -> Bool {
        guard let lastPullAt else { return true }
        return now.timeIntervalSince(lastPullAt) >= configPullMinInterval
    }

    /// Whether `sync`'s raw output shows the specific failure ticket
    /// 11018cb484 was about: this clone's local TICKET table is missing a
    /// column the incoming ticket artifact's crosslinker just tried to
    /// write, because `configuration pull ticket` was never run against
    /// this clone (or the remote's schema changed since it last was).
    /// Fossil surfaces this as a plain SQLite "no such column: ..." error
    /// out of the crosslinking step (src/tkt.c).
    nonisolated static func indicatesMissingTicketColumn(_ output: String) -> Bool {
        output.lowercased().contains("no such column")
    }

    /// Formats a one-line summary of how long each phase of a sync took and
    /// appends it to Fossil's own output, so the maintainer can see where
    /// the wall-clock time actually goes (ticket d4d02c604f: sync got ~5x
    /// slower once a ticket-config pull, and the rebuild it triggers, ran
    /// before every sync). This is meant to stay in every build permanently,
    /// not be a one-off debug print.
    nonisolated static func appendPhaseTimings(
        to output: String,
        ticketConfigPullSeconds: TimeInterval?,
        syncSeconds: TimeInterval,
        skinPullSeconds: TimeInterval?
    ) -> String {
        func phase(_ name: String, _ seconds: TimeInterval?) -> String {
            guard let seconds else { return "\(name) skipped" }
            return "\(name) \(String(format: "%.2f", seconds))s"
        }
        let line = "[Stone timing] " + [
            phase("ticket-config pull", ticketConfigPullSeconds),
            phase("sync", syncSeconds),
            phase("skin pull", skinPullSeconds),
        ].joined(separator: " | ")
        return output.isEmpty ? line : output + "\n\n" + line
    }

    /// Appends the after-sync conversation scan's own timing to `lastSyncLog`,
    /// right after whichever repo's sync-phase timings are already there, so
    /// the "View Log" sheet shows where a whole "Sync All" spent its time,
    /// not just the last repo's own sync/config-pull phases.
    func appendRequestScanTiming(ran: Bool, seconds: TimeInterval) {
        let line = ran
            ? "[Stone timing] conversation scan \(String(format: "%.2f", seconds))s"
            : "[Stone timing] conversation scan skipped (nothing received)"
        lastSyncLog = lastSyncLog.isEmpty ? line : lastSyncLog + "\n" + line
    }

    /// Pull + push against the repository's configured remote.
    ///
    /// Ticket config used to be pulled (with a full local TICKET table
    /// rebuild) before every single sync of every repo -- ticket 11018cb484
    /// fixed a real self-healing gap but made every sync pay for it, which
    /// is the bulk of the ~5x slowdown ticket d4d02c604f reports. Now the
    /// pull only happens when sync's own crosslinker proves it's actually
    /// needed (a missing column), or when a day has passed since the last
    /// refresh -- see `isConfigPullDue` and `indicatesMissingTicketColumn`.
    @discardableResult
    ///
    /// With no network path it doesn't start: it throws `.offline` and
    /// records nothing, so no spinner shows and the last real result stays.
    func sync(_ repo: Repo, trigger: SyncTrigger) async throws -> String {
        guard NetworkStatus.shared.online else { throw StoreError.offline }
        syncingRepos.insert(repo.id)
        defer {
            syncingRepos.remove(repo.id)
            if appPostWaiting.remove(repo.id) != nil, repos.contains(where: { $0.id == repo.id }) {
                Task { _ = try? await self.sync(repo, trigger: .appPost) }
            }
        }
        do {
            // Only posts recorded before this sync began can have gone with it.
            let pending = AppPosts.pending(repo.fileName)
            let output = try await runSync(repo, trigger: trigger)
            let status = Self.status(forOutput: output)
            record(status, trigger: trigger, log: output, for: repo.id)
            // A pull from the standby sent nothing: its posts wait, unasked.
            if case .success = status, !standbyUsed.contains(repo.id) {
                await confirmAppPosts(repo, pending, trigger: trigger, log: output)
            }
            return output
        } catch {
            var log = error.localizedDescription
            if case .fossil(let message)? = error as? StoreError { log = message }
            record(Self.status(for: error), trigger: trigger, log: log, for: repo.id)
            throw error
        }
    }

    /// Sends an app's new post (ocx_host_v1 forum_post): syncs now, or, if
    /// a sync is running, once more right after it.
    func syncAfterAppPost(_ repo: Repo) {
        if syncingRepos.contains(repo.id) {
            appPostWaiting.insert(repo.id)
        } else {
            Task { _ = try? await sync(repo, trigger: .appPost) }
        }
    }

    /// After a sync, the server confirms each app post still pending on
    /// this phone (AppPosts, from ocx_host_v1's forum_post). One it has is
    /// done; one it lacks is a fault shown as this sync's result, with the
    /// cause when the server says it: a login without Check-In (`i`) gets
    /// "pull only", which Fossil's client never prints, so the post would
    /// otherwise sit on the phone with "Synced" shown (One Place, Dec 3).
    /// Nothing is retried here; Fossil's next sync offers the post again.
    /// A post the server never takes keeps the repository's sync shown as
    /// failed, by design: it is only on this phone until someone acts.
    /// Checked only after a sync that succeeded, so a more specific failure
    /// (a refused login, a local fault) is never overwritten.
    func confirmAppPosts(_ repo: Repo, _ pending: [String], trigger: SyncTrigger, log: String) async {
        let key = repo.fileName
        guard !pending.isEmpty, let remote = repo.remoteURL, !remote.isEmpty,
              let session = RemoteSession(remoteURL: remote, password: CredentialStore.password(for: repo.id)) else { return }
        var missing: [String] = []
        for hash in pending {
            do {
                if try await session.hasArtifact(hash) { AppPosts.remove(hash, key) } else { missing.append(hash) }
            } catch {
                let why = "Stone couldn't check that the server has an app's post \(hash.prefix(10)): \(error.localizedDescription)"
                logOnce("confirm \(repo.name)", "\(repo.name): \(why)")
                record(.failure(why), trigger: trigger, log: log, for: repo.id)
                return
            }
        }
        guard !missing.isEmpty else { return }
        let posts = missing.map { String($0.prefix(10)) }.joined(separator: ", ")
        let status: RepoSyncStatus
        if await session.canCheckIn() == false {
            status = .authFailed("Pull only: this login has no Check-In (i) on the server, so it took nothing from this phone. "
                                 + "An app's post (\(posts)) is only on this phone.")
        } else {
            status = .failure("The server doesn't have an app's post (\(posts)) after this sync; it is only on this phone.")
        }
        let text: String
        switch status {
        case .authFailed(let s), .failure(let s): text = s
        default: text = ""
        }
        logOnce("unconfirmed \(repo.name) \(posts)", "\(repo.name): \(text)")
        record(status, trigger: trigger, log: log, for: repo.id)
    }
    /// A fault that repeats on every sync is written to the Hang Log once a
    /// launch, so a stuck post doesn't use up the log's app-fault budget.
    private func logOnce(_ key: String, _ what: String) {
        guard !loggedFaults.contains(key) else { return }
        loggedFaults.insert(key)
        HangLog.fault(what)
    }

    /// Posted when a repo's sync ends, whatever its result; app pages'
    /// /chat-poll waits wake on it (PluginSchemeHandler).
    static let syncFinished = Notification.Name("StoneRepoSyncFinished")

    private func record(_ status: RepoSyncStatus, trigger: SyncTrigger, log: String, for id: UUID) {
        let readOnly = repos.first(where: { $0.id == id })?.readOnly == true
        syncRecords[id] = RepoSyncRecord(status: status, trigger: trigger, finishedAt: Date(), log: log,
                                         readOnly: readOnly)
        NotificationCenter.default.post(name: Self.syncFinished, object: nil)
    }

    /// The bridge's line when it ended a sync because no data came for its
    /// idle limit (StoneFossil.c, the stall watcher), or nil (forum
    /// bf03cfb54e). Only for a run that failed: the bridge may also have
    /// ended a quiet connection that wasn't the run's own. Checked first
    /// for a failed run, whose output also reads as a connection failure
    /// with a vaguer reason.
    nonisolated static func detectStall(_ output: String) -> String? {
        output.split(separator: "\n").first(where: { $0.hasPrefix("Stone ended this sync:") }).map(String.init)
    }

    /// A network command the bridge ended for lack of data goes in the
    /// Hang Log with what it was ("sync Stone") and the network the phone
    /// uses now. It isn't retried
    /// here; the next sync comes from the usual triggers.
    static func logStall(_ what: String, _ result: FossilEngine.CommandResult) {
        guard !result.succeeded || detectConnectionFailure(result.output) != nil,
              let line = detectStall(result.output) else { return }
        HangLog.fault("\(what) stalled. \(line) Network now: \(NetworkStatus.shared.kind).")
    }

    /// What a sync that ran to the end achieved. Ground truth (ticket
    /// f0c612c027): a LOCAL SQLite failure must be checked before a server
    /// refusal, since a local authorizer error's own text would otherwise
    /// match detectAuthFailure's "not authorized" check. Ground truth
    /// (ticket 94ea2161f5): a rejected push must be checked before trusting
    /// the sent/received counts, since Fossil can exit 0 with a plausible
    /// "sent" count while the server refused the content.
    nonisolated static func status(forOutput output: String) -> RepoSyncStatus {
        if let reason = detectLocalSQLiteFailure(output) { return .localFailure(reason) }
        if let reason = detectAuthFailure(output) { return .authFailed(reason) }
        if let reason = detectConnectionFailure(output) { return .failure(reason) }
        let counts = parseArtifactCounts(output) ?? (sent: 0, received: 0)
        return .success(sent: counts.sent, received: counts.received)
    }

    /// What a sync that threw amounts to, with the same order of checks.
    nonisolated static func status(for error: Error) -> RepoSyncStatus {
        if case .fossil(let message)? = error as? StoreError {
            if let line = detectStall(message) { return .failure(line) }
            if let reason = detectLocalSQLiteFailure(message) { return .localFailure(reason) }
            if let reason = detectAuthFailure(message) { return .authFailed(reason) }
            if let reason = detectConnectionFailure(message) { return .failure(reason) }
        }
        if case .standby(let message)? = error as? StoreError {
            return .failure(message.components(separatedBy: "\n\n").first ?? message)
        }
        return .failure(error.localizedDescription)
    }

    private func runSync(_ repo: Repo, trigger: SyncTrigger) async throws -> String {
        guard let remote = repo.remoteURL, !remote.isEmpty else {
            throw StoreError.noRemote
        }
        let password = CredentialStore.password(for: repo.id)
        var authURL = try Self.urlWithPassword(remote, password: password)
        let path = fileURL(for: repo).path
        standbyUsed.remove(repo.id)
        // Which server this sync used, said first in its log when it wasn't
        // the main one; the standby's host when it was.
        var server = ""
        var standbyHost: String?

        var ticketConfigPullSeconds: TimeInterval?
        var skinPullSeconds: TimeInterval?

        // What this phone made and hasn't sent, read before the sync: a
        // push empties `unsent` even when the server then refuses it.
        let held = await Task.detached { Self.unsentRids(path) }.value
        // A read-only clone pulls; the Sync button still tries a full sync.
        var verb = repo.readOnly == true && trigger != .syncButton ? "pull" : "sync"

        var syncStartedAt = Date()
        HangLog.doing("\(verb) \(repo.name)")
        var result = await engine.run([verb, authURL, "-R", path])
        HangLog.doing("\(verb) \(repo.name) done")
        Self.logStall("\(verb) \(repo.name)", result)
        var syncSeconds = Date().timeIntervalSince(syncStartedAt)

        // The main server couldn't be reached (never a refusal): pull the
        // same repository from the standby host, if one is set. The standby
        // is a read-only mirror without the server's logins (BQ2, Dec 13),
        // so the pull is anonymous and nothing from this phone is sent.
        if Self.shouldTryStandby(result.output),
           let standby = Self.standbyURL(remote, standby: UserDefaults.standard.string(forKey: Self.standbyHostKey) ?? "") {
            let why = Self.detectConnectionFailure(result.output) ?? "the server never answered"
            let host = URLComponents(string: standby)?.host ?? standby
            verb = "pull"
            authURL = standby
            syncStartedAt = Date()
            HangLog.doing("pull \(repo.name) from standby")
            result = await engine.run(["pull", authURL, "-R", path])
            HangLog.doing("pull \(repo.name) from standby done")
            Self.logStall("pull \(repo.name) from standby", result)
            syncSeconds += Date().timeIntervalSince(syncStartedAt)
            standbyUsed.insert(repo.id)
            standbyHost = host
            server = "The main server couldn't be reached (\(why)), so Stone pulled from standby \(host), a read-only copy. "
                + "Posts and check-ins made on this phone wait for the main server.\n\n"
        }

        if verb == "sync", Self.refusedWrite(result.output) {
            // This login may only read here: mark it, keep what couldn't go,
            // and pull. Not a retry of the same thing: a pull asks for no
            // more than the login has.
            setReadOnly(repo.id, true, holding: held)
            verb = "pull"
            syncStartedAt = Date()
            HangLog.doing("pull \(repo.name)")
            result = await engine.run(["pull", authURL, "-R", path])
            HangLog.doing("pull \(repo.name) done")
            Self.logStall("pull \(repo.name)", result)
            syncSeconds += Date().timeIntervalSince(syncStartedAt)
        } else if verb == "sync", result.succeeded, repo.readOnly == true {
            // A full sync went through: this login may write here now.
            setReadOnly(repo.id, false, holding: [])
        }

        if !result.succeeded, Self.indicatesMissingTicketColumn(result.output) {
            // Self-heal (ticket 11018cb484's original case): sync itself
            // just proved this clone's schema is stale, so pull-and-rebuild
            // now and retry once, rather than leaving the repo broken until
            // some future once-a-day window opens.
            let pullStartedAt = Date()
            await pullTicketConfig(authURL: authURL, path: path)
            ticketConfigPullSeconds = Date().timeIntervalSince(pullStartedAt)
            recordTicketConfigPull(for: repo.id)

            syncStartedAt = Date()
            HangLog.doing("\(verb) \(repo.name) again")
            result = await engine.run([verb, authURL, "-R", path])
            HangLog.doing("\(verb) \(repo.name) done")
            Self.logStall("\(verb) \(repo.name)", result)
            syncSeconds += Date().timeIntervalSince(syncStartedAt)
        } else if result.succeeded, standbyHost == nil, Self.isConfigPullDue(lastPullAt: repo.lastTicketConfigPullAt) {
            // Not broken, but ticket config also carries report/edit setup
            // that can legitimately drift without ever producing a sync
            // error -- refresh it at most once a day so that isn't silently
            // stale forever either.
            let pullStartedAt = Date()
            await pullTicketConfig(authURL: authURL, path: path)
            ticketConfigPullSeconds = Date().timeIntervalSince(pullStartedAt)
            recordTicketConfigPull(for: repo.id)
        }

        guard result.succeeded, Self.detectConnectionFailure(result.output) == nil else {
            lastSyncLog = server + Self.appendPhaseTimings(
                to: result.output,
                ticketConfigPullSeconds: ticketConfigPullSeconds,
                syncSeconds: syncSeconds,
                skinPullSeconds: nil
            )
            if let standbyHost {
                // The standby's refusal is about its anonymous access, never
                // this login's password: said as its own failure.
                throw StoreError.standby(Self.standbyFailure(result.output, host: standbyHost) + "\n\n" + lastSyncLog)
            }
            throw StoreError.fossil(lastSyncLog)
        }
        if let standbyHost, Self.detectAuthFailure(result.output) != nil {
            lastSyncLog = server + result.output
            throw StoreError.standby(Self.standbyFailure(result.output, host: standbyHost) + "\n\n" + lastSyncLog)
        }

        if standbyHost == nil, Self.isConfigPullDue(lastPullAt: repo.lastSkinPullAt) {
            let pullStartedAt = Date()
            await pullSkinConfig(authURL: authURL, path: path)
            skinPullSeconds = Date().timeIntervalSince(pullStartedAt)
            recordSkinPull(for: repo.id)
        }

        var annotated = server + Self.appendPhaseTimings(
            to: result.output,
            ticketConfigPullSeconds: ticketConfigPullSeconds,
            syncSeconds: syncSeconds,
            skinPullSeconds: skinPullSeconds
        )
        if standbyHost != nil {
            // Pulled from the standby: this login's own access is unknown
            // here, so its read-only mark and held items stay as they were.
            lastSyncLog = annotated
            lastSyncReceivedCounts[repo.id] = Self.parseArtifactCounts(result.output)?.received ?? 0
            return annotated
        }
        if self.repos.first(where: { $0.id == repo.id })?.uvSync == true {
            annotated += "\n\n" + (await syncUnversioned(repo, authURL: authURL, path: path))
        }
        if verb == "pull" {
            // Read-only here: anything made on this phone can't go, and
            // that's a failure, never hidden behind the pull's success.
            let waiting = Set(held).union(self.repos.first(where: { $0.id == repo.id })?.unsendable ?? [])
            setReadOnly(repo.id, true, holding: Array(waiting))
            let posts = AppPosts.pending(repo.fileName).count
            if !waiting.isEmpty || posts > 0 {
                let what = waiting.isEmpty ? "\(posts) app post(s)" : "\(waiting.count) thing(s)"
                lastSyncLog = annotated
                throw StoreError.fossil("\(what) made on this phone can't be sent: this login may only read \(repo.name) here.\n\n" + annotated)
            }
            annotated = "Read-only here: this login may only read \(repo.name), so Stone pulled it and sent nothing.\n\n" + annotated
        }
        lastSyncLog = annotated
        lastSyncReceivedCounts[repo.id] = Self.parseArtifactCounts(result.output)?.received ?? 0
        return annotated
    }

    /// The server's answer to a sync from a login without write, as opposed
    /// to a local SQLite authorizer's "not authorized" (ticket f0c612c027).
    /// Fossil's xfer.c says it two ways: "Error: not authorized to write"
    /// when this clone offers something unsent, and, with nothing to send,
    /// "Server says: pull only - not authorized to push" on the second and
    /// later round trips (2.26 hides it on the first). Both, through
    /// Stone's own Fossil against a read-only login on aarch64-1, Dec 11;
    /// the second is what Verify's Baseball Beagle and Airport Game rows
    /// met on build eb54bf5ba0 (stone post 1604e39053).
    nonisolated static func refusedWrite(_ output: String) -> Bool {
        output.range(of: "not authorized to write", options: .caseInsensitive) != nil
            || output.range(of: "pull only - not authorized to push", options: .caseInsensitive) != nil
    }

    /// Fossil's record of artifacts made in this clone and not yet sent
    /// (its unsent table, less private ones): forum posts, tickets, wiki,
    /// check-ins. Pulled artifacts never enter it.
    nonisolated static func unsentRids(_ path: String) -> [Int] {
        FossilQuery.rows(path, "SELECT rid FROM unsent EXCEPT SELECT rid FROM private")
            .compactMap { $0.first.flatMap { Int($0) } }
    }

    /// The app whose repository this is asked for its unversioned files
    /// (<meta name="stone-uv-sync" content="on">): kept, so every later
    /// sync runs `uv sync` too, and the first one starts now. True once
    /// asked; an app that stops asking leaves it (files it shared stay
    /// shared).
    func setUVSync(_ id: UUID) {
        guard let idx = repos.firstIndex(where: { $0.id == id }), repos[idx].uvSync != true else { return }
        repos[idx].uvSync = true
        save()
        PluginHost.UVSyncState.shared.set(fileURL(for: repos[idx]).path, on: true, refused: repos[idx].uvRefused)
        syncAfterAppPost(repos[idx])
    }

    private func setUVRefused(_ id: UUID, _ why: String?) {
        guard let idx = repos.firstIndex(where: { $0.id == id }) else { return }
        PluginHost.UVSyncState.shared.set(fileURL(for: repos[idx]).path, on: repos[idx].uvSync == true, refused: why)
        guard repos[idx].uvRefused != why else { return }
        repos[idx].uvRefused = why
        save()
    }

    /// An opted-in repository's unversioned files (Repo.uvSync), both ways:
    /// `uv sync`, which a login without y (write unversioned) may run too,
    /// as a pull. A plain sync or pull never carries them (Fossil 2.26
    /// sync.c: only -u or the uv-sync setting), and `pull -u` fails with
    /// "missing or incorrect password" from Stone's Fossil, so this is its
    /// own step. Fossil drops an upload the server refuses without a word;
    /// a dry run afterward still has it to send and says the server won't
    /// take it. That is said for the app (STONE_UV_SYNC_REFUSED) and in the
    /// sync's log, never hidden; but only the upload was refused, so the
    /// sync stays a success and keeps what it and the uv pull brought (The
    /// One Place, Dec 12: a read-only family member still gets new games).
    private func syncUnversioned(_ repo: Repo, authURL: String, path: String) async -> String {
        HangLog.doing("uv sync \(repo.name)")
        let result = await engine.run(["uv", "sync", authURL, "-R", path])
        HangLog.doing("uv sync \(repo.name) done")
        Self.logStall("uv sync \(repo.name)", result)
        // Fossil's own output stays out of the sync's log: a status is read
        // from that log (status(forOutput:)), and words such as "not
        // authorized" from this step would retell the main sync's result.
        guard result.succeeded else {
            return "\(repo.name)'s unversioned files didn't sync this time; the rest of the sync did."
        }
        let check = await engine.run(["uv", "sync", "-n", "-v", authURL, "-R", path])
        guard check.succeeded else { return "Unversioned files synced; whether all of this phone's went up isn't known." }
        let refused = Self.uvUploadRefused(check.output)
        setUVRefused(repo.id, refused)
        if let refused { return "Unversioned files pulled. " + refused }
        return "Unversioned files synced."
    }

    /// The words a dry-run `uv sync -n -v` prints when files made here are
    /// still unsent because the server refuses this login's upload (Fossil
    /// 2.26 xfer.c "uv-pull-only"), as Stone says them; nil otherwise.
    nonisolated static func uvUploadRefused(_ output: String) -> String? {
        guard output.range(of: "Unable to push unversioned content", options: .caseInsensitive) != nil else { return nil }
        return "The server won't take files an app shared from this phone: this login lacks write-unversioned (y) there."
    }

    private func setReadOnly(_ id: UUID, _ readOnly: Bool, holding: [Int]) {
        guard let idx = repos.firstIndex(where: { $0.id == id }) else { return }
        let unsendable = readOnly ? holding.sorted() : []
        guard repos[idx].readOnly != readOnly || (repos[idx].unsendable ?? []) != unsendable else { return }
        repos[idx].readOnly = readOnly
        repos[idx].unsendable = unsendable
        save()
    }

    private func recordTicketConfigPull(for id: UUID, at date: Date = Date()) {
        guard let idx = repos.firstIndex(where: { $0.id == id }) else { return }
        repos[idx].lastTicketConfigPullAt = date
        save()
    }

    private func recordSkinPull(for id: UUID, at date: Date = Date()) {
        guard let idx = repos.firstIndex(where: { $0.id == id }) else { return }
        repos[idx].lastSkinPullAt = date
        save()
    }

    /// Pulls the remote's ticket configuration (schema + report/edit
    /// setup) into this clone, overwriting whatever it has -- including
    /// rebuilding the local TICKET table, which `configuration pull`
    /// triggers automatically once it touches the ticket area
    /// (configure.c's configure_rebuild()/ticket_rebuild()). `--overwrite`
    /// is required: a plain pull is `INSERT OR IGNORE` and no-ops on
    /// every key this clone already has, i.e. all of them past the first
    /// clone. Best-effort, matching disableLocalauthSetting's precedent:
    /// a failure here doesn't block the clone/sync itself.
    private func pullTicketConfig(authURL: String, path: String) async {
        HangLog.doing("ticket-config pull")
        let result = await engine.run(["configuration", "pull", "ticket", authURL, "--overwrite", "-R", path])
        Self.logStall("ticket-config pull", result)
        HangLog.doing("ticket-config pull done")
    }

    /// Pulls the remote's skin configuration into this clone. Same
    /// `--overwrite` reasoning as pullTicketConfig(_:_:).
    private func pullSkinConfig(authURL: String, path: String) async {
        HangLog.doing("skin pull")
        let result = await engine.run(["configuration", "pull", "skin", authURL, "--overwrite", "-R", path])
        Self.logStall("skin pull", result)
        HangLog.doing("skin pull done")
    }

    /// Detect a LOCAL SQLite failure inside this phone's own clone -- ground
    /// truth for ticket f0c612c027: a stale second SQLite connection
    /// (previously MaintainerRequestScanner's own, before it was moved onto
    /// Fossil's bundled library) or any other cause can leave Fossil's
    /// authorizer/protection state confused, so the FIRST write Fossil
    /// attempts against a clone -- typically its own post-sync `DELETE FROM
    /// unsent` cleanup -- is refused with SQLITE_AUTH. That message reads
    /// `SQLITE_AUTH(23): not authorized in "DELETE FROM unsent"`, which
    /// naively matches detectAuthFailure's "not authorized" check even
    /// though no server was ever involved -- callers MUST check this
    /// function BEFORE detectAuthFailure, so a local error is never
    /// misreported as "the server refused the push."
    ///
    /// Recognized by Fossil's own error-formatting convention (src/db.c's
    /// `db_err()`, built from SQLite's symbolic result-code name + the
    /// numeric code + `sqlite3_errmsg()`): `SQLITE_<NAME>(<code>): <msg>`,
    /// e.g. `SQLITE_AUTH(23)`, `SQLITE_BUSY(5)`, `SQLITE_CORRUPT(11)` -- any
    /// SQLite error surfaces this way, not just SQLITE_AUTH, and all of
    /// them are equally "this phone's own database," never the server.
    nonisolated static func detectLocalSQLiteFailure(_ output: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "SQLITE_[A-Z_]+\\(\\d+\\):\\s*(.+)") else {
            return nil
        }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: range),
              let msgRange = Range(match.range(at: 1), in: output)
        else { return nil }
        let detail = output[msgRange].trimmingCharacters(in: .whitespacesAndNewlines)
        return "this phone's own local database rejected a write (\(detail)) -- not a server response"
    }

    /// Detect the specific ground-truth failure mode behind ticket
    /// 94ea2161f5: a stale/rotated remote password. Confirmed against
    /// Fossil's real source (src/xfer.c): the server rejects a bad login
    /// with a plain "error login failed" card, which the client prints as
    /// "Error: login failed" -- but for a non-autosync `fossil sync` (what
    /// RepoStore.sync() runs) that IS a hard error, so it should already
    /// surface via the thrown .fossil(...) case. The more insidious path is
    /// src/xfer.c's server-sent "pull only ..." message: the client obeys
    /// it (silently disables pushing for the rest of the session) WITHOUT
    /// ever printing it, so a sync can still report a plausible-looking
    /// "Artifacts sent" count from an earlier round (e.g. a bookkeeping
    /// cluster) while the real content never goes out -- exactly "sent 1"
    /// with nothing actually delivered. Scanned against BOTH a successful
    /// sync's raw output and a thrown failure's message, so this catches
    /// the case whichever exit path Fossil actually takes.
    ///
    /// Callers MUST check detectLocalSQLiteFailure(_:) first (ticket
    /// f0c612c027): a local SQLite authorizer error's own text contains
    /// "not authorized", which this function's check below would otherwise
    /// misclassify as the server refusing a push.
    nonisolated static func detectAuthFailure(_ output: String) -> String? {
        let lower = output.lowercased()
        if lower.contains("login failed") {
            return "the server rejected the login -- the saved password for this remote is probably wrong or has been changed"
        }
        if lower.contains("not authorized") {
            return "the server said this login is not authorized to push"
        }
        if lower.range(of: "pull only", options: .caseInsensitive) != nil {
            return "the server put this sync in pull-only mode"
        }
        return nil
    }

    /// Settings' standby server: a host serving the same repositories at
    /// the same paths (BQ2's node on another cloud, Dec 13), or "" for none.
    nonisolated static let standbyHostKey = "standbyHost"

    /// The repository's remote at the standby host, with no login: scheme,
    /// host and port from `standby`; path and query from `remote`. The
    /// standby has none of the main server's logins (BQ2, Dec 13), so it is
    /// pulled anonymously. nil when no standby is set, it isn't a URL, or
    /// it is the main server itself.
    nonisolated static func standbyURL(_ remote: String, standby: String) -> String? {
        let text = standby.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let to = URLComponents(string: text), let scheme = to.scheme, let host = to.host, !host.isEmpty,
              var comps = URLComponents(string: remote) else { return nil }
        guard comps.host?.lowercased() != host.lowercased() || comps.port != to.port else { return nil }
        comps.scheme = scheme
        comps.host = host
        comps.port = to.port
        comps.user = nil
        comps.password = nil
        return comps.string
    }

    /// Why a pull from the standby gave nothing, in words that never blame
    /// this login's password: the pull was anonymous. Fossil's answer to an
    /// anonymous pull the server won't serve is "Error: not authorized to
    /// read" (Stone's bridge against a local server, aarch64-1, Dec 13).
    nonisolated static func standbyFailure(_ output: String, host: String) -> String {
        let start = "The main server couldn't be reached, and standby \(host) "
        if detectAuthFailure(output) != nil {
            return start + "doesn't let an anonymous pull read this repository. Nothing changed on this phone; posts and check-ins wait for the main server."
        }
        let why = detectConnectionFailure(output) ?? detectStall(output)
            ?? output.split(separator: "\n").first.map(String.init) ?? "gave no answer"
        return start + "couldn't be used either (\(why)). Posts and check-ins wait for the main server."
    }

    /// Whether a sync's output is the main server not being reached, and
    /// nothing else: never a refused login or a fault in this phone's own
    /// clone, which a second server wouldn't change.
    nonisolated static func shouldTryStandby(_ output: String) -> Bool {
        detectLocalSQLiteFailure(output) == nil && detectAuthFailure(output) == nil
            && detectConnectionFailure(output) != nil
    }

    /// A sync that never reached the server. Fossil prints its error, then
    /// "Round-trips: 0" and exits 0, so without this check Stone reported
    /// "Synced" (maintainer, Nov 17 11:03 pm: "SSL: cannot connect to proxy
    /// 127.0.0.1:59979 (Connection refused)", then "Round-trips: 0"). Any
    /// real exchange takes at least one round trip.
    nonisolated static func detectConnectionFailure(_ output: String) -> String? {
        guard output.range(of: #"Round-trips:\s*0\b"#, options: .regularExpression) != nil else { return nil }
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let error = lines.first { line in
            let lower = line.lowercased()
            return line.hasPrefix("SSL:") || lower.contains("cannot connect")
                || lower.contains("unable to") || lower.hasPrefix("error")
        }
        return error ?? "the server never answered"
    }
    /// Parses Fossil's non-interactive sync summary line
    /// (`Round-trips: N   Artifacts sent: X  received: Y`, src/xfer.c
    /// `zBriefFormat`, printed exactly once when stdout isn't a tty) out of a
    /// `sync`/`clone` command's raw output. `nil` if the line isn't present
    /// (e.g. the command failed before any round-trip).
    ///
    /// This exists because a successful exit code alone does not mean
    /// anything was actually pushed: a remote identity lacking write
    /// capability makes Fossil silently decline to send content while still
    /// exiting 0. Surfacing the real sent/received counts, rather than a
    /// blanket "Sync complete," makes that silent no-op visible.
    nonisolated static func parseArtifactCounts(_ output: String) -> (sent: Int, received: Int)? {
        guard let regex = try? NSRegularExpression(
            pattern: "Artifacts sent:\\s*(\\d+)\\s+received:\\s*(\\d+)"
        ) else { return nil }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: range),
              let sentRange = Range(match.range(at: 1), in: output),
              let receivedRange = Range(match.range(at: 2), in: output),
              let sent = Int(output[sentRange]),
              let received = Int(output[receivedRange])
        else { return nil }
        return (sent, received)
    }

    /// Sync every repository that has a remote configured, one at a time (the
    /// same `sync(_:)` used by the per-repo screen). Repos without a remote
    /// are skipped. Runs sequentially so we never hammer a remote with
    /// concurrent requests.
    ///
    /// `shouldContinue` is polled before each repo's sync starts (ticket
    /// 1a55c5d8b8: a BGTask's expiration handler needs a way to stop this
    /// loop early). It is deliberately never consulted *during* a repo's
    /// sync -- Swift `Task` cancellation cannot interrupt the synchronous C
    /// call inside `FossilEngine.run` once it has started, and `StoneFossil.c`
    /// only ever leaves its process-wide lock held for the duration of one
    /// in-flight `fossil_main()` call (see invoke_fossil's comment). So the
    /// one safe place to stop is between repos, after the current command has
    /// already returned and released the lock normally -- never mid-command.
    ///
    /// Each repo's result is recorded by `sync(_:)` (`syncRecords`), which
    /// its status icon shows; nothing pops up.
    func syncAll(trigger: SyncTrigger = .syncAll, shouldContinue: () -> Bool = { true }) async {
        guard !isSyncingAll, NetworkStatus.shared.online else { return }
        isSyncingAll = true
        resetReceivedTally()
        defer { isSyncingAll = false }

        for repo in repos {
            guard shouldContinue() else { break }
            guard repo.remoteURL != nil else { continue }
            _ = try? await sync(repo, trigger: trigger)
        }
    }

    /// Rename a repository. Only the display label changes; the `.fossil` file
    /// keeps its (UUID-suffixed) name, so nothing on disk needs to move.
    func rename(_ repo: Repo, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = repos.firstIndex(where: { $0.id == repo.id }) else { return }
        repos[idx].name = trimmed
        save()
    }

    func updateRemote(_ repo: Repo, remoteURL: String?, password: String?) {
        guard let idx = repos.firstIndex(where: { $0.id == repo.id }) else { return }
        repos[idx].remoteURL = (remoteURL?.isEmpty == true) ? nil : remoteURL
        if let password, !password.isEmpty {
            CredentialStore.setPassword(password, for: repo.id)
        }
        save()
    }

    func delete(_ repo: Repo) {
        AppPosts.clear(repo.fileName)
        try? fileManager.removeItem(at: fileURL(for: repo))
        CredentialStore.delete(for: repo.id)
        repos.removeAll { $0.id == repo.id }
        save()
    }

    // MARK: - Helpers

    enum StoreError: LocalizedError, Equatable {
        case fossil(String)
        case noRemote
        case passwordNeedsUsername
        case offline
        /// The main server couldn't be reached and the standby didn't give
        /// a pull: the reason, then the log. Never a refused login of the
        /// user's, since the standby is pulled anonymously.
        case standby(String)

        var errorDescription: String? {
            switch self {
            case .fossil(let msg): return msg.isEmpty ? "Fossil command failed." : msg
            case .noRemote: return "This repository has no remote configured."
            case .offline: return "This phone is offline."
            case .standby(let msg): return msg
            case .passwordNeedsUsername:
                return "A password needs a username in the remote URL first — e.g. https://user@host/repo, not just https://host/repo."
            }
        }
    }

    private static func fileName(for name: String) -> String {
        let safe = name.replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = safe.isEmpty ? "repo" : safe
        return "\(base)-\(UUID().uuidString.prefix(8)).fossil"
    }

    /// Inject a password into a remote URL's userinfo so Fossil can authenticate
    /// non-interactively. Username, if any, must already be part of `remote`
    /// (e.g. `https://user@host/repo`) -- a password with no username would
    /// silently become an empty-username credential, which Fossil rejects, so
    /// that combination is refused up front instead.
    ///
    /// Internal rather than private so tests can exercise this pure
    /// validation logic directly, without going through the real Keychain
    /// (CredentialStore) or a network call -- see
    /// RepoStoreSyncCredentialTests, which used to inject the password via
    /// CredentialStore.setPassword() and hit `sync()`'s real network path.
    /// That depended on the Keychain write actually succeeding, which is not
    /// reliable for an unsigned test target (mac-acceptance-test.sh runs
    /// with CODE_SIGNING_ALLOWED=NO); a silently-failed SecItemAdd left
    /// password() returning nil, so this function never threw and the test
    /// fell through to a real, doomed network request instead.
    ///
    /// `nonisolated`, matching combinedRemoteURL/splitRemoteURL/
    /// parseArtifactCounts below: this is pure string/URL manipulation with
    /// no UI dependency, but RepoStore itself is @MainActor, and a `static
    /// func` on a @MainActor type is actor-isolated by default unless told
    /// otherwise -- without this, the compiler correctly rejects calling it
    /// from a synchronous, non-isolated context (exactly what
    /// RepoStoreSyncCredentialTests' non-async XCTAssertThrowsError call
    /// sites are).
    nonisolated static func urlWithPassword(_ remote: String, password: String?) throws -> String {
        guard let password, !password.isEmpty else { return remote }
        guard var comps = URLComponents(string: remote) else { return remote }
        guard let user = comps.user, !user.isEmpty else {
            throw StoreError.passwordNeedsUsername
        }
        comps.password = password
        return comps.string ?? remote
    }

    /// Combines a bare server URL and a username into one URL string with the
    /// username as userinfo (e.g. host `https://host/repo` + username `stone`
    /// -> `https://stone@host/repo`). An empty username leaves `host`
    /// unchanged (anonymous). Used by the add/edit-remote UI so the username
    /// is its own field rather than something the operator has to know to
    /// type into the URL by hand.
    nonisolated static func combinedRemoteURL(host: String, username: String) -> String {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, var comps = URLComponents(string: host) else { return host }
        comps.user = trimmedUser
        return comps.string ?? host
    }

    /// The inverse of `combinedRemoteURL`: splits a stored remote URL (which
    /// may carry a username as userinfo) into its bare host/path form and the
    /// username, for prefilling edit UI. Never returns a password -- that
    /// only ever lives in the Keychain via `CredentialStore`.
    nonisolated static func splitRemoteURL(_ remote: String) -> (host: String, username: String) {
        guard var comps = URLComponents(string: remote) else { return (remote, "") }
        let username = comps.user ?? ""
        comps.user = nil
        comps.password = nil
        return (comps.string ?? remote, username)
    }
}
