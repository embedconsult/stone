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

    /// New posts by someone else in one conversation, found by the last scan.
    struct NewPosts {
        let repo: Repo
        let summary: ConversationSummary
        let posts: [ConversationPost]
    }

    private let defaults: UserDefaults
    private var choosing: Set<ConversationID> = []
    private static let lastReadKey = "conversationLastReadV1"
    private static let notifiedKey = "conversationNotifiedV1"
    private static let chosenKey = "conversationChosenV1"

    /// Conversation storage key -> julian day of the newest post read here.
    private var lastRead: [String: Double]
    /// Repo id -> hashes of posts already notified (or already present when
    /// the repo was first scanned). Also holds each chosen thread's history
    /// at selection time under its conversation storage key.
    private var notified: [String: [String]]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lastRead = (defaults.dictionary(forKey: Self.lastReadKey) as? [String: Double]) ?? [:]
        notified = (defaults.dictionary(forKey: Self.notifiedKey) as? [String: [String]]) ?? [:]
        let saved = defaults.data(forKey: Self.chosenKey)
            .flatMap { try? JSONDecoder().decode([ConversationID].self, from: $0) } ?? []
        chosen = saved.filter { $0.kind == .thread }
    }

    func isChosen(_ id: ConversationID) -> Bool {
        chosen.contains(id)
    }

    func choose(_ id: ConversationID, fossilPath: String? = nil) async {
        guard id.kind == .thread, !isChosen(id), choosing.insert(id).inserted else { return }
        defer { choosing.remove(id) }
        if let fossilPath {
            // A thread outside the conversation list has no scan history yet.
            let history = await Task.detached(priority: .utility) {
                let sql = """
                SELECT b.uuid FROM forumpost f JOIN blob b ON b.rid = f.fpid
                JOIN blob root ON root.rid = f.froot WHERE root.uuid = \(FossilQuery.quote(id.key))
                """
                return FossilQuery.rows(fossilPath, sql).compactMap(\.first)
            }.value
            if !history.isEmpty { notified[id.storageKey] = history }
        }
        chosen.append(id)
        persistChosen()
    }

    func unchoose(_ id: ConversationID) {
        guard isChosen(id) else { return }
        chosen.removeAll { $0 == id }
        notified.removeValue(forKey: id.storageKey)
        persistChosen()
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
    func refresh(repos: [Repo], fossilPath: (Repo) -> String) async -> [NewPosts] {
        var all: [ConversationSummary] = []
        var outcomes: [NewPosts] = []
        for repo in repos {
            let path = fossilPath(repo)
            let login = Self.login(for: repo)
            let chosen = Set(self.chosen.filter { $0.repoID == repo.id })
            let conversations = await Self.participating(repoID: repo.id, fossilPath: path, login: login, chosen: chosen)
            let repoKey = repo.id.uuidString
            let firstScan = notified[repoKey] == nil
            let previouslyNotified = notified[repoKey].map(Set.init)
            var nowNotified: Set<String> = []

            for conversation in conversations {
                guard let latest = conversation.posts.last else { continue }
                let key = conversation.id.storageKey
                if firstScan && lastRead[key] == nil {
                    lastRead[key] = latest.mtime
                }
                let status = conversation.id.kind == .thread
                    ? await Self.status(conversation.posts, fossilPath: path) : nil
                let summary = ConversationSummary(
                    id: conversation.id, title: conversation.title, latest: latest,
                    unread: ConversationBook.unread(conversation.posts, login: login, lastRead: lastRead[key] ?? 0,
                                                   newForDays: SettingsView.newForDaysSetting),
                    status: status)
                all.append(summary)

                var fresh = ConversationBook.newForNotification(conversation.posts, login: login,
                                                                notified: previouslyNotified)
                if isChosen(conversation.id) {
                    // If selection couldn't read the clone, baseline on its first scan.
                    let history = notified[key] ?? conversation.posts.map(\.hash)
                    notified[key] = history
                    let seen = Set(history)
                    fresh.removeAll { seen.contains($0.hash) }
                }
                if !fresh.isEmpty {
                    var withBodies = fresh
                    if conversation.id.kind == .thread {
                        withBodies = await ConversationReader.fillBodies(fresh, fossilPath: path)
                    }
                    outcomes.append(NewPosts(repo: repo, summary: summary, posts: withBodies))
                }
                for post in conversation.posts where !ConversationBook.isOwn(post, login: login) {
                    nowNotified.insert(post.hash)
                }
            }
            notified[repoKey] = Array(nowNotified)
        }
        summaries = all.sorted { $0.latest.mtime > $1.latest.mtime }
        persist()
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
                                      chosen: Set<ConversationID>) async -> [ConversationReader.Loaded] {
        let (loaded, ticketsTouched) = await Task.detached(priority: .utility) {
            (ConversationReader.all(repoID: repoID, fossilPath: fossilPath),
             ConversationReader.ticketParticipants(fossilPath: fossilPath, login: login))
        }.value
        var result: [ConversationReader.Loaded] = []
        for var conversation in loaded {
            guard !conversation.posts.isEmpty else { continue }
            let last = conversation.posts.count - 1
            if conversation.posts[last].body == nil,
               let read = await ConversationReader.body(hash: conversation.posts[last].hash, fossilPath: fossilPath) {
                conversation.posts[last].body = read.body
                conversation.posts[last].mimetype = read.mimetype
            }
            let touched = conversation.id.kind == .ticket && ticketsTouched.contains(conversation.id.key)
            if chosen.contains(conversation.id) || touched || ConversationBook.participates(posts: conversation.posts, login: login,
                                                        latestBody: conversation.posts[last].body) {
                result.append(conversation)
            }
        }
        return result
    }

    private func persist() {
        defaults.set(lastRead, forKey: Self.lastReadKey)
        defaults.set(notified, forKey: Self.notifiedKey)
    }

    private func persistChosen() {
        persist()
        if let data = try? JSONEncoder().encode(chosen) {
            defaults.set(data, forKey: Self.chosenKey)
        }
    }
}
