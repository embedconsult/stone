import Foundation

/// Chosen threads and conversations the signed-in login takes part in across
/// every repo, with this phone's read markers and notification history.
///
/// A conversation counts when the login wrote any post in it (starting it
/// included), or when the latest post names it on a `For:` line. The login is
/// the username in the repo's remote URL -- the identity Fossil syncs as --
/// falling back to the commit-author setting for a repo without one.
@MainActor
final class ConversationStore: ObservableObject {
    static let shared = ConversationStore()

    /// Newest activity first.
    @Published private(set) var summaries: [ConversationSummary] = []
    @Published private(set) var chosen: [ConversationID]

    var totalUnread: Int { summaries.reduce(0) { $0 + $1.unread } }
    var titlesByID: [ConversationID: String] {
        Dictionary(summaries.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    /// New posts by someone else in one conversation, found by the last scan.
    struct NewPosts {
        let repo: Repo
        let summary: ConversationSummary
        let posts: [ConversationPost]
        var choice: UUID? = nil
    }

    private let defaults: UserDefaults
    private static let lastReadKey = "conversationLastReadV1"
    private static let notifiedKey = "conversationNotifiedV1"
    private static let chosenKey = "conversationChosenV1"
    private static let handledKey = "conversationChosenHandledV1"

    /// Conversation storage key -> julian day of the newest post read here.
    private var lastRead: [String: Double]
    /// Repo id -> hashes of posts already notified (or already present when
    /// the repo was first scanned).
    private var notified: [String: [String]]

    private struct ThreadHistory {
        let choice = UUID()
        var handled: Set<String>
    }
    private var threadHistory: [ConversationID: ThreadHistory] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lastRead = (defaults.dictionary(forKey: Self.lastReadKey) as? [String: Double]) ?? [:]
        notified = (defaults.dictionary(forKey: Self.notifiedKey) as? [String: [String]]) ?? [:]
        let saved = defaults.data(forKey: Self.chosenKey)
            .flatMap { try? JSONDecoder().decode([ConversationID].self, from: $0) } ?? []
        let handled = defaults.dictionary(forKey: Self.handledKey) as? [String: [String]] ?? [:]
        chosen = []
        for id in saved where id.kind == .thread && threadHistory[id] == nil {
            // Earlier builds kept the selection baseline in the repo dictionary.
            let legacy = notified.removeValue(forKey: id.storageKey)
            guard let hashes = handled[id.storageKey] ?? legacy, !hashes.isEmpty else { continue }
            threadHistory[id] = ThreadHistory(handled: Set(hashes))
            chosen.append(id)
        }
    }

    func isChosen(_ id: ConversationID) -> Bool {
        threadHistory[id] != nil
    }

    func choose(_ id: ConversationID, loadHistory: () async -> Set<String>?) async -> Bool {
        guard id.kind == .thread else { return false }
        if isChosen(id) { return true }
        let history = await loadHistory()
        if isChosen(id) { return true }
        guard let history, !history.isEmpty else { return false }
        threadHistory[id] = ThreadHistory(handled: history)
        chosen.append(id)
        persistChosen()
        return true
    }

    func choose(_ id: ConversationID, in store: RepoStore) async -> Bool {
        guard let repo = store.reposByID[id.repoID] else { return false }
        let path = store.fileURL(for: repo).path
        let success = await choose(id) {
            let history = await Task.detached(priority: .utility) {
                let sql = """
                SELECT b.uuid FROM forumpost f JOIN blob b ON b.rid = f.fpid
                JOIN blob root ON root.rid = f.froot WHERE root.uuid = \(FossilQuery.quote(id.key))
                """
                // Stone's own read, as the scan's: the app-filtered read would leave
                // out private posts the scan then sees as new.
                return FossilQuery.ownRows(path, sql)?.compactMap(\.first)
            }.value
            guard let history, store.reposByID[id.repoID] != nil else { return nil }
            return Set(history)
        }
        if success { await refreshBadge(in: store) }
        return success
    }

    func unchoose(_ id: ConversationID) {
        guard threadHistory.removeValue(forKey: id) != nil else { return }
        chosen.removeAll { $0 == id }
        persistChosen()
    }

    func unchoose(_ id: ConversationID, in store: RepoStore) async {
        unchoose(id)
        await refreshBadge(in: store)
    }

    func removeChoices(for repoID: UUID) -> Bool {
        let removed = chosen.filter { $0.repoID == repoID }
        guard !removed.isEmpty else { return false }
        for id in removed { threadHistory.removeValue(forKey: id) }
        chosen.removeAll { $0.repoID == repoID }
        persistChosen()
        return true
    }

    func refreshBadge(in store: RepoStore) async {
        await refresh(repos: store.repos, updateNotifications: false, fossilPath: { store.fileURL(for: $0).path })
        await NotificationManager.shared.updateBadge(totalUnread)
    }

    // After reading bodies, a newer choice may already have seeded these posts.
    func postsToNotify(_ outcome: NewPosts) -> [ConversationPost] {
        let id = outcome.summary.id
        guard let history = threadHistory[id] else { return outcome.choice == nil ? outcome.posts : [] }
        if outcome.choice == history.choice { return outcome.posts }
        let posts = outcome.posts.filter { !history.handled.contains($0.hash) }
        threadHistory[id]?.handled.formUnion(posts.map(\.hash))
        if !posts.isEmpty { persistHandled() }
        return posts
    }

    nonisolated static func login(for repo: Repo) -> String {
        if let remote = repo.remoteURL {
            let user = RepoStore.splitRemoteURL(remote).username
            if !user.isEmpty { return user }
        }
        return UserDefaults.standard.string(forKey: "commitAuthor") ?? "stone"
    }

    /// Rebuilds `summaries` from every repo's clone, and returns what is new
    /// since the last scan for notifying. The first scan of a repo takes
    /// everything already there as read and notified, so history never
    /// floods the phone.
    @discardableResult
    func refresh(repos: [Repo], updateNotifications: Bool = true, fossilPath: (Repo) -> String) async -> [NewPosts] {
        var all: [ConversationSummary] = []
        var outcomes: [NewPosts] = []
        let choices = self.chosen
        for repo in repos {
            let path = fossilPath(repo)
            let login = Self.login(for: repo)
            let chosen = Set(choices.filter { $0.repoID == repo.id })
            let conversations = await Self.participating(repoID: repo.id, fossilPath: path, login: login, chosen: chosen)
            let repoKey = repo.id.uuidString
            let firstScan = notified[repoKey] == nil
            let previouslyNotified = notified[repoKey].map(Set.init)
            var nowNotified: Set<String> = []

            for (conversation, participates) in conversations {
                guard let latest = conversation.posts.last else { continue }
                let id = conversation.id
                let key = id.storageKey
                if firstScan && lastRead[key] == nil {
                    lastRead[key] = latest.mtime
                }
                let status = conversation.id.kind == .thread
                    ? await Self.status(conversation.posts, fossilPath: path) : nil
                let summary = ConversationSummary(
                    id: id, title: conversation.title, latest: latest,
                    unread: ConversationBook.unread(conversation.posts, login: login, lastRead: lastRead[key] ?? 0,
                                                   newForDays: SettingsView.newForDaysSetting),
                    status: status)
                all.append(summary)
                guard updateNotifications else { continue }

                let choice = threadHistory[id]?.choice
                let fresh: [ConversationPost]
                if var history = threadHistory[id] {
                    fresh = ConversationBook.handleChosen(conversation.posts, login: login, handled: &history.handled)
                    threadHistory[id] = history
                } else {
                    fresh = participates
                        ? ConversationBook.newForNotification(conversation.posts, login: login, notified: previouslyNotified)
                        : []
                }
                if !fresh.isEmpty {
                    var withBodies = fresh
                    if conversation.id.kind == .thread {
                        withBodies = await ConversationReader.fillBodies(fresh, fossilPath: path)
                    }
                    outcomes.append(NewPosts(repo: repo, summary: summary, posts: withBodies, choice: choice))
                }
                if participates {
                    for post in conversation.posts where !ConversationBook.isOwn(post, login: login) {
                        nowNotified.insert(post.hash)
                    }
                }
            }
            if updateNotifications { notified[repoKey] = Array(nowNotified) }
        }
        if choices == chosen {
            summaries = all.sorted { $0.latest.mtime > $1.latest.mtime }
        }
        persist()
        if updateNotifications { persistHandled() }
        return outcomes
    }

    /// Posts of one conversation, bodies read, oldest first.
    func posts(for id: ConversationID, fossilPath: String, newest: Int = .max) async -> (title: String, posts: [ConversationPost])? {
        let loaded: ConversationReader.Loaded? = await Task.detached(priority: .userInitiated) {
            switch id.kind {
            case .thread:
                return ConversationReader.threads(repoID: id.repoID, fossilPath: fossilPath).first { $0.id == id }
            case .ticket:
                return ConversationReader.tickets(repoID: id.repoID, fossilPath: fossilPath).first { $0.id == id }
            }
        }.value
        guard let loaded else { return nil }
        let posts = await ConversationReader.fillNewest(loaded.posts, newest: newest, fossilPath: fossilPath)
        return (loaded.title, posts)
    }

    /// Marks everything up to `mtime` read in `id`.
    func markRead(_ id: ConversationID, upTo mtime: Double) {
        let key = id.storageKey
        guard (lastRead[key] ?? 0) < mtime else { return }
        lastRead[key] = mtime
        if let index = summaries.firstIndex(where: { $0.id == id }) {
            summaries[index].unread = 0
        }
        persist()
    }

    /// Marks every conversation in `list` read up to its latest post.
    func markAllRead(_ list: [ConversationSummary]) {
        for summary in list where summary.unread > 0 {
            markRead(summary.id, upTo: summary.latest.mtime)
        }
    }

    /// A thread's session status, reading only the bodies it needs: the
    /// first post (is it a run, and to which node?), then the node's posts.
    /// Bodies are cached by hash, so each is read once.
    private static func status(_ posts: [ConversationPost], fossilPath: String) async -> AgentStatus? {
        guard let first = posts.first,
              let head = await ConversationReader.fillBodies([first], fossilPath: fossilPath).first,
              let run = OCXMessage(head.body ?? ""), run.kind == "run", let node = run.to else { return nil }
        var filled = posts
        filled[0] = head
        let fromNode = filled.indices.filter { filled[$0].author == node && filled[$0].body == nil }
        let read = await ConversationReader.fillBodies(fromNode.map { filled[$0] }, fossilPath: fossilPath)
        for (index, post) in zip(fromNode, read) { filled[index] = post }
        return AgentStatus.read(filled)
    }

    /// Include chosen threads even when the login hasn't taken part.
    private static func participating(repoID: UUID, fossilPath: String, login: String,
                                      chosen: Set<ConversationID>) async -> [(ConversationReader.Loaded, Bool)] {
        let (loaded, ticketsTouched) = await Task.detached(priority: .utility) {
            (ConversationReader.all(repoID: repoID, fossilPath: fossilPath),
             ConversationReader.ticketParticipants(fossilPath: fossilPath, login: login))
        }.value
        var result: [(ConversationReader.Loaded, Bool)] = []
        for var conversation in loaded {
            guard !conversation.posts.isEmpty else { continue }
            let last = conversation.posts.count - 1
            if conversation.posts[last].body == nil,
               let read = await ConversationReader.body(hash: conversation.posts[last].hash, fossilPath: fossilPath) {
                conversation.posts[last].body = read.body
                conversation.posts[last].mimetype = read.mimetype
            }
            let touched = conversation.id.kind == .ticket && ticketsTouched.contains(conversation.id.key)
            let participates = touched || ConversationBook.participates(posts: conversation.posts, login: login,
                                                                       latestBody: conversation.posts[last].body)
            if participates || chosen.contains(conversation.id) {
                result.append((conversation, participates))
            }
        }
        return result
    }

    private func persist() {
        defaults.set(lastRead, forKey: Self.lastReadKey)
        defaults.set(notified, forKey: Self.notifiedKey)
    }

    private func persistChosen() {
        persistHandled()
        persist()
        if let data = try? JSONEncoder().encode(chosen) {
            defaults.set(data, forKey: Self.chosenKey)
        }
    }

    private func persistHandled() {
        let handled = Dictionary(uniqueKeysWithValues: threadHistory.map { ($0.key.storageKey, Array($0.value.handled)) })
        defaults.set(handled, forKey: Self.handledKey)
    }
}
