import Foundation

/// A Fossil repository managed by the app.
///
/// `Repo` is pure data: identity plus where the `.fossil` file lives and the
/// optional remote it syncs with. It deliberately knows nothing about the
/// engine, the UI, or credentials — those live in their own components.
struct Repo: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var name: String

    /// File name of the `.fossil` database within the app's repositories
    /// directory. Stored as a name (not an absolute URL) so the record stays
    /// valid across app container path changes between launches.
    var fileName: String

    /// Remote sync URL, if any (e.g. "https://example.com/myrepo").
    /// The password, when present, is stored separately in the Keychain.
    var remoteURL: String?

    /// When this clone last pulled `configuration ... ticket` from its
    /// remote (ticket d4d02c604f). `RepoStore.sync` uses this to cap the
    /// proactive refresh to at most once a day per repo, since every pull
    /// makes Fossil rebuild the entire local TICKET table
    /// (`configure_rebuild`/`ticket_rebuild`) -- expensive on a repo with
    /// thousands of tickets. `nil` (e.g. an index persisted before this
    /// field existed) is treated as "never pulled," so it's due immediately.
    var lastTicketConfigPullAt: Date?

    /// Same idea as `lastTicketConfigPullAt`, for `configuration ... skin`.
    /// Skin is purely cosmetic, so it only needs the once-a-day cap, never
    /// the schema-mismatch self-heal ticket config also does.
    var lastSkinPullAt: Date?

    /// The server refused this clone's login a push: it may only read here
    /// (Fossil cap i missing). Syncs then pull, and the repo's status shows
    /// "read-only here" (stone run 92e392368a: Verify's Ball Beagle sync).
    /// The Sync button still tries a full sync, so a later grant shows on
    /// a tap. `nil`, as in an index saved before this field, means false.
    var readOnly: Bool?

    /// Artifacts made on this phone (Fossil's unsent table) that a read-only
    /// sync couldn't send, by rid. Kept here because a refused push still
    /// empties `unsent`. Any of them makes a read-only sync a failure.
    var unsendable: [Int]?

    /// Its app asked for the repository's unversioned files, with
    /// <meta name="stone-uv-sync" content="on"> (The One Place, Dec 12:
    /// opt-in per repository, never for all). Each sync then also runs
    /// `fossil uv sync`. `nil` means false.
    var uvSync: Bool?

    /// Why the server wouldn't take unversioned files made on this phone,
    /// from the last sync that checked; `nil` when it took them all.
    var uvRefused: String?

    init(id: UUID = UUID(), name: String, fileName: String, remoteURL: String? = nil,
         lastTicketConfigPullAt: Date? = nil, lastSkinPullAt: Date? = nil) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.remoteURL = remoteURL
        self.lastTicketConfigPullAt = lastTicketConfigPullAt
        self.lastSkinPullAt = lastSkinPullAt
    }
}
