import Darwin
import Network
import SwiftUI
import UserNotifications
import WebKit

/// The hand checks, read from the wiki page "Hand checks" in the phone's
/// copy of the repo the app is built from. It's data, not part of the app:
/// a wiki edit syncs to the phone and, not being a check-in, starts no build
/// (stone, 2026-10-27: "that hand check should have been data driven";
/// three of four builds had changed only the list, then ios/VERIFY.md).
/// Lines starting "- " that end with the check-in they are for, in
/// parentheses, are checks; other bullets, such as help text, are not
/// (opus-stone, 2026-10-27: four help bullets showed as checks). A
/// "Report:" line names the forum thread (its first post's full hash)
/// where the summary of a run is posted.
struct VerifyList: Equatable {
    var reportThread: String?
    var checks: [String]

    static func parse(_ text: String) -> VerifyList {
        var report: String?
        var checks: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("report:") {
                let value = line.dropFirst("report:".count).trimmingCharacters(in: .whitespaces)
                if value.count >= 10, value.allSatisfy(\.isHexDigit) { report = value.lowercased() }
            } else if line.hasPrefix("- ") {
                let check = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if checkin(of: check) != nil { checks.append(check) }
            }
        }
        return VerifyList(reportThread: report, checks: checks)
    }

    static let page = "Hand checks"

    /// The check-in a line is for: its last parenthesized run of hex digits,
    /// such as "(79a9936235)".
    static func checkin(of check: String) -> String? {
        guard check.hasSuffix(")"), let open = check.lastIndex(of: "(") else { return nil }
        let inside = check[check.index(after: open)..<check.index(before: check.endIndex)]
        return inside.count >= 6 && inside.allSatisfy(\.isHexDigit) ? inside.lowercased() : nil
    }

    /// The checks this build asks for: those whose check-in it includes
    /// (or when Stone can't tell: the check-in, or the build's own, isn't
    /// in this copy yet), less those an `audited` tag in
    /// the same copy records as passed, so a passed line needs no removal.
    func pending(build: String?, fossilPath: String) -> [String] {
        let passed = Set(FossilQuery.rows(fossilPath,
            "SELECT value FROM tagxref JOIN tag USING(tagid) WHERE tagname = 'sym-audited' AND value IS NOT NULL")
            .compactMap(\.first)
            .flatMap { $0.components(separatedBy: "\n") }
            .filter { $0.hasPrefix("- pass: ") }
            .map { String($0.dropFirst("- pass: ".count)) })
        let buildKnown = build.map { !FossilQuery.rows(fossilPath,
            "SELECT 1 FROM blob WHERE uuid LIKE \(FossilQuery.quote($0 + "%")) LIMIT 1").isEmpty } ?? false
        return checks.filter { check in
            if passed.contains(where: { $0 == check || $0.hasPrefix(check + " (") }) { return false }
            guard let build, buildKnown, let target = Self.checkin(of: check) else { return true }
            let known = FossilQuery.rows(fossilPath,
                "SELECT 1 FROM blob WHERE uuid LIKE \(FossilQuery.quote(target + "%")) LIMIT 1")
            guard !known.isEmpty else { return true }
            let included = FossilQuery.rows(fossilPath, """
                WITH RECURSIVE anc(rid) AS (
                  SELECT rid FROM blob WHERE uuid LIKE \(FossilQuery.quote(build + "%"))
                  UNION SELECT plink.pid FROM plink JOIN anc ON plink.cid = anc.rid)
                SELECT 1 FROM anc JOIN blob USING(rid)
                WHERE blob.uuid LIKE \(FossilQuery.quote(target + "%")) LIMIT 1
                """)
            return !included.isEmpty
        }
    }
}

/// One line of the run's result, automatic or by hand.
struct VerifyOutcome: Identifiable, Equatable {
    let id = UUID()
    let name: String
    var passed: Bool?
    var detail: String = ""
}

/// The text recorded for a run: the `audited` tag's value and the post.
enum VerifyReport {
    enum Verdict: String {
        case pass, fail, incomplete
    }

    /// "fail" when any line failed; "pass" only when every line passed;
    /// otherwise "incomplete": nothing failed, but some hand checks were
    /// left unmarked, and the tag must not claim what nobody looked at.
    static func verdict(auto: [VerifyOutcome], hand: [VerifyOutcome]) -> Verdict {
        let all = auto + hand
        if all.contains(where: { $0.passed == false }) { return .fail }
        if all.allSatisfy({ $0.passed == true }) { return .pass }
        return .incomplete
    }

    static func summary(auto: [VerifyOutcome], hand: [VerifyOutcome]) -> String {
        let autoPassed = auto.filter { $0.passed == true }.count
        let handPassed = hand.filter { $0.passed == true }.count
        let handFailed = hand.filter { $0.passed == false }.count
        let unmarked = hand.count - handPassed - handFailed
        var text = "automatic \(autoPassed)/\(auto.count), by hand \(handPassed) passed, \(handFailed) failed"
        if unmarked > 0 { text += ", \(unmarked) not checked" }
        return text
    }

    /// Every outcome on its own line, capped so a tag stays small.
    static func details(auto: [VerifyOutcome], hand: [VerifyOutcome]) -> String {
        // One line each: a detail's own line breaks become spaces, so no
        // detail can start a line that reads as a pass.
        func line(_ o: VerifyOutcome, cap: Int = .max) -> String {
            let mark = o.passed == true ? "pass" : o.passed == false ? "FAIL" : "not checked"
            let detail = String(o.detail.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(cap))
            return "- \(mark): \(o.name)" + (detail.isEmpty ? "" : " (\(detail))")
        }
        // Hand checks are always kept whole: a later run reads their passes
        // back from this tag (VerifyList.pending). Failed automatic checks
        // are always kept too, each detail capped, so the cap never hides a
        // failure (build 698b3516dcae's one failure fell past it). The
        // passes fill what is left of the 4,000 characters, whole lines only.
        var lines = hand.map { line($0) } + auto.filter { $0.passed == false }.map { line($0, cap: 300) }
        var size = lines.reduce(0) { $0 + $1.count + 1 }
        for o in auto where o.passed != false {
            let next = line(o)
            if size + next.count + 1 > 4_000 { lines.append("…"); break }
            lines.append(next)
            size += next.count + 1
        }
        return lines.joined(separator: "\n")
    }
}

/// One verification run's state, kept for the app's lifetime: leaving the
/// screen (to look at a repo, a conversation, Settings) must not lose the
/// automatic results or the hand marks made so far.
@MainActor
final class VerifySession: ObservableObject {
    static let shared = VerifySession()
    @Published var auto: [VerifyOutcome] = []
    @Published var hand: [VerifyOutcome] = []
    @Published var running = false
    @Published var recording = false
    @Published var resultText: String?
}

/// Verify This Build: runs the automatic checks, takes Pass or Fail on each
/// hand check from the "Hand checks" wiki page, then records the run as an `audited` tag on
/// the build's own check-in (in whichever clone has it) and posts a one-line
/// summary to the thread the page names. Both are plain Fossil artifacts
/// written to the clone and pushed by the sync that follows.
struct VerifyView: View {
    @EnvironmentObject private var store: RepoStore
    private let identity = BuildIdentity()
    @State private var list: VerifyList?
    @State private var listSource: String?

    @ObservedObject private var session = VerifySession.shared

    var body: some View {
        Form {
            Section {
                LabeledContent("Build", value: identity.label)
                LabeledContent("Check-in", value: identity.fossilCheckin.map { String($0.prefix(12)) } ?? "unknown")
            } footer: {
                if identity.fossilCheckin == nil {
                    Text("This build doesn't say which Fossil check-in it came from, so results can be posted but not tagged.")
                }
            }

            Section("Automatic") {
                if session.auto.isEmpty && !session.running {
                    Text("Not run yet.").foregroundStyle(.secondary)
                }
                ForEach(session.auto) { outcome in
                    HStack(alignment: .top) {
                        mark(outcome.passed)
                        VStack(alignment: .leading) {
                            Text(outcome.name)
                            if !outcome.detail.isEmpty {
                                LogText(text: outcome.detail, font: .caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Button(session.running ? "Checking…" : "Run automatic checks") {
                    Task { await runAutomatic() }
                }
                .disabled(session.running)
            }

            Section {
                if session.hand.isEmpty {
                    Text(list == nil
                         ? "No clone on this phone has a \"\(VerifyList.page)\" wiki page."
                         : "Nothing to check by hand for this build.")
                        .foregroundStyle(.secondary)
                }
                ForEach($session.hand) { $outcome in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(outcome.name)
                        Picker("Result", selection: $outcome.passed) {
                            Text("Not checked").tag(Bool?.none)
                            Text("Pass").tag(Bool?.some(true))
                            Text("Fail").tag(Bool?.some(false))
                        }
                        .pickerStyle(.segmented)
                        TextField("Note (optional)", text: $outcome.detail, axis: .vertical)
                            .font(.callout)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("By hand")
            } footer: {
                if let listSource {
                    Text("From the \"\(VerifyList.page)\" wiki page in \(listSource), as of its last sync. Lines already passed, or for check-ins this build doesn't include, are left out.")
                }
            }

            Section {
                Button(session.recording ? "Recording…" : "Record results") {
                    Task { await record() }
                }
                .disabled(session.recording || session.running || session.auto.isEmpty)
                if let text = session.resultText {
                    Text(text).font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Adds an audited tag (pass, fail, or incomplete when some lines are left unchecked) with every line above to this build's check-in, posts a one-line summary to the thread the wiki page names, and syncs.")
            }
        }
        .navigationTitle("Verify This Build")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadList() }
    }

    @ViewBuilder
    private func mark(_ passed: Bool?) -> some View {
        switch passed {
        case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case false?: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case nil: ProgressView()
        }
    }

    // MARK: The hand checks

    /// Reads the wiki page from the clone that has this build's check-in,
    /// else from the first clone that has the page. Fills the hand checks
    /// only when the session has none, so marks already made survive.
    private func loadList() async {
        let tag = FossilQuery.quote("wiki-" + VerifyList.page)
        var source: (Repo, String)?
        if let checkin = identity.fossilCheckin, let (repo, path, _) = await clone(containing: checkin) {
            source = (repo, path)
        }
        if source == nil, let (repo, path, _) = await find("SELECT 'page' FROM tag WHERE tagname = \(tag)") {
            source = (repo, path)
        }
        guard let (repo, path) = source else { return }
        let page = await FossilEngine.shared.run(["wiki", "export", VerifyList.page, "-R", path])
        guard page.succeeded else { return }
        let parsed = VerifyList.parse(page.output)
        let build = identity.fossilCheckin
        let pending = await Task.detached { parsed.pending(build: build, fossilPath: path) }.value
        list = parsed
        listSource = repo.name
        if session.hand.isEmpty {
            session.hand = pending.map { VerifyOutcome(name: $0) }
        }
    }

    // MARK: Automatic checks

    private func runAutomatic() async {
        session.running = true
        defer { session.running = false }
        session.auto = []

        let version = await FossilEngine.shared.run(["version"])
        session.auto.append(VerifyOutcome(name: "Fossil runs", passed: version.succeeded,
                                  detail: version.output.trimmingCharacters(in: .whitespacesAndNewlines)))

        for repo in store.repos {
            let repoStore = store
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<1_000 {
                withExtendedLifetime(repoStore.fileURL(for: repo)) {}
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            let timing = String(format: "1,000 repository paths in %.3f ms (under 5 ms required)",
                                Double(elapsed) / 1_000_000)
            let path = repoStore.fileURL(for: repo).path
            let rows = await Task.detached { FossilQuery.rows(path, "SELECT count(*) FROM blob") }.value
            let count = rows.first?.first ?? ""
            let opened = count.isEmpty ? "couldn't read the clone" : "\(count) artifacts"
            session.auto.append(VerifyOutcome(name: "\(repo.name) opens and builds paths quickly",
                                              passed: !count.isEmpty && elapsed < 5_000_000,
                                              detail: "\(opened), \(timing)"))
        }

        for repo in store.repos {
            guard let remote = repo.remoteURL, var parts = URLComponents(string: remote) else { continue }
            parts.user = nil
            parts.password = nil
            var outcome = VerifyOutcome(name: "\(repo.name)'s server answers")
            if let url = parts.url {
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    outcome.passed = status > 0 && status < 500
                    outcome.detail = "HTTP \(status)"
                } catch {
                    outcome.passed = false
                    outcome.detail = error.localizedDescription
                }
            } else {
                outcome.passed = false
                outcome.detail = "not a valid address"
            }
            session.auto.append(outcome)
        }

        session.auto.append(await longThreadKeepsUp())
        session.auto.append(await conversationMemory())
        session.auto.append(await hangIsLogged())
        session.auto.append(await stalledSyncEnds())
        session.auto.append(await replyBeforeNextSync())
        session.auto.append(await syncInsideWriteRefused())
        session.auto.append(await extraRemoteSyncs())
        session.auto.append(await appSqlAnswers())
        session.auto.append(await appReadsPost())
        session.auto.append(failedFetchSaysWhy())
        session.auto.append(binaryPageWhole())
        session.auto.append(await labWorkerRuns())
        session.auto.append(await AppMenuProbe.browserStorage())
        session.auto.append(await appMenuHook())
        session.auto.append(await fullScreenOptIn())
        session.auto.append(await uvSyncOptIn())
        session.auto.append(await hostCacheChecks())
        session.auto.append(await hostV1FetchChecks())
        session.auto.append(await appFossilAllowed())
        session.auto.append(await hostV1Writes())
        session.auto.append(await serverConfirmsArtifacts())
        session.auto.append(ocxMessagesAgree())
        session.auto.append(await chatReadAnswers())
        session.auto.append(contentsOf: await appsRun())
        session.auto.append(await fourAppRequests())
        session.auto.append(contentsOf: await syncsShowTruth())

        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        session.auto.append(VerifyOutcome(name: "Notifications allowed", passed: allowed,
                                  detail: allowed ? "" : "turned off in iOS Settings, or never asked"))
    }

    private func footprint() throws -> Int64 {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, info.phys_footprint > 0 else {
            throw NSError(domain: "Stone.Verify", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Couldn't read physical footprint (task_info returned \(status))"
            ])
        }
        return Int64(info.phys_footprint)
    }

    @MainActor
    private func measureBubbles(_ posts: ArraySlice<ConversationPost>, scene: UIWindowScene) async throws
        -> (bytes: Int64, ms: Double) {
        let before = try footprint()
        let cache = BubbleView.RenderCache()
        let bounds = scene.coordinateSpace.bounds
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
        }
        window.frame = bounds.offsetBy(dx: -2 * bounds.width, dy: 0)
        // This lays out long posts on the main thread on purpose, so it may
        // itself pass the Hang Log's half second: label any such entry.
        HangLog.doing("Verify This Build: drawing \(posts.count) long posts on purpose to measure memory; a freeze here is expected")
        let start = CACurrentMediaTime()
        let host = UIHostingController(rootView: ScrollView {
            VStack(spacing: 12) {
                ForEach(posts) { post in
                    BubbleView(post: post, own: post.author == "You", reply: {}, choose: { _ in },
                               showWhole: {}, decided: false, fossilPath: nil, renderCache: cache)
                        .equatable()
                        .id(post.hash)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }.defaultScrollAnchor(.bottom))
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
        let ms = (CACurrentMediaTime() - start) * 1_000
        // Leave the window attached across frames so Core Animation can commit.
        try await Task.sleep(for: .milliseconds(50))
        return (try footprint() - before, ms)
    }

    @MainActor
    private func conversationMemory() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "A long conversation's first screen uses less memory", passed: false)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            outcome.detail = "No active window scene"
            return outcome
        }
        let line = "Here are **more words** about the `code` and a [link](https://example.com/). "
        let posts = (0..<100).map { index -> ConversationPost in
            var body = "Post \(index). "
            body += String(repeating: line, count: (4_000 - body.utf8.count) / line.utf8.count)
            body += String(repeating: "x", count: 4_000 - body.utf8.count)
            return ConversationPost(hash: "verify-\(index)", author: index.isMultiple(of: 2) ? "You" : "Sam",
                                    mtime: 2_460_000 + Double(index) / 1440, body: body,
                                    mimetype: "text/markdown", inReplyTo: nil)
        }
        do {
            let full = try await measureBubbles(posts.suffix(100), scene: scene)
            try await Task.sleep(for: .milliseconds(500))
            let page = ConversationView.pageSize
            let first = try await measureBubbles(posts.suffix(page), scene: scene)
            outcome.detail = String(format: "100 posts: %+.2f MB; \(page) posts: %+.2f MB. Main-thread layout: %.1f ms and %.1f ms",
                                    Double(full.bytes) / 1e6, Double(first.bytes) / 1e6, full.ms, first.ms)
            outcome.passed = full.bytes > 0 && first.bytes <= full.bytes / 2
        } catch {
            outcome.detail = error.localizedDescription
        }
        return outcome
    }

    /// Hand check 19, made automatic: the longest thread on this phone
    /// loads as its screen loads it (the newest page, e81cde4143) within
    /// two seconds, ends at the clone's newest post in that thread, and has
    /// text in every post of that page. Asked for on stone forum
    /// 212c1ae20d: routine hand steps end (maintainer, Nov 19).
    private func longThreadKeepsUp() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "Longest thread opens at its newest posts within 2 s")
        var longest: (repo: Repo, path: String, root: String, count: Int, newest: String)?
        for repo in store.repos {
            let path = store.fileURL(for: repo).path
            let row = await Task.detached { () -> [String]? in
                guard !FossilQuery.columns(path, table: "forumpost").isEmpty else { return nil }
                return FossilQuery.rows(path, """
                    SELECT b.uuid, count(*),
                      (SELECT n.uuid FROM forumpost g JOIN blob n ON n.rid = g.fpid
                       WHERE g.froot = f.froot ORDER BY g.fmtime DESC LIMIT 1)
                    FROM forumpost f JOIN blob b ON b.rid = f.froot
                    GROUP BY f.froot ORDER BY count(*) DESC LIMIT 1
                    """).first
            }.value
            guard let row, row.count == 3, let count = Int(row[1]) else { continue }
            if count > (longest?.count ?? 0) { longest = (repo, path, row[0], count, row[2]) }
        }
        guard let longest else {
            outcome.passed = nil
            outcome.detail = "no forum threads on this phone"
            return outcome
        }
        let id = ConversationID(repoID: longest.repo.id, kind: .thread, key: longest.root)
        let page = ConversationView.pageSize
        let started = Date()
        let result = await ConversationStore.shared.posts(for: id, fossilPath: longest.path, newest: page)
        let seconds = Date().timeIntervalSince(started)
        guard let result else {
            outcome.passed = false
            outcome.detail = "couldn't load \(longest.root.prefix(10)) in \(longest.repo.name)"
            return outcome
        }
        let shown = result.posts.suffix(page)
        let unread = shown.filter { $0.body == nil }.count
        // The clone's newest post in the thread (an edit counts as its
        // post, so its hash is the one shown).
        let atNewest = shown.contains { $0.hash == longest.newest }
        outcome.passed = seconds < 2 && unread == 0 && atNewest
        outcome.detail = "\"\(result.title)\" in \(longest.repo.name): \(result.posts.count) posts, newest \(shown.count) in "
            + String(format: "%.2f", seconds) + " s"
            + (unread > 0 ? "; \(unread) without text" : "")
            + (atNewest ? "" : "; doesn't reach the newest post")
        return outcome
    }

    /// Hand check 20, made automatic: freezes the screen for 2.5 s on
    /// purpose (allowing for the probe interval and half-second timeout) and checks that
    /// the hang log (df86c49754) noted it, with the
    /// step just before and how long it lasted. Asked for on stone forum
    /// 212c1ae20d.
    private func hangIsLogged() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "A 2.5 s freeze is noted in the Hang Log")
        guard HangLog.threshold == 0.5 else {
            outcome.passed = false
            outcome.detail = "Expected a 0.5 s timeout, found \(HangLog.threshold) s"
            return outcome
        }
        let before = HangLog.shared.text()
        HangLog.doing("Verify This Build: freezing the screen for 2.5 s on purpose")
        Thread.sleep(forTimeInterval: 2.5)
        // The watchdog writes its second line once the screen answers.
        try? await Task.sleep(for: .seconds(1))
        let after = HangLog.shared.text()
        let added = after.hasPrefix(before) ? String(after.dropFirst(before.count)) : after
        let lines = added.split(separator: "\n").map(String.init)
        let stopped = lines.contains { $0.contains("Stone stopped answering") && $0.contains("on purpose") }
        let ended = lines.last { $0.contains("answering again after") }
        outcome.passed = stopped && ended != nil
        outcome.detail = !stopped ? "no entry was written for the freeze"
            : ended.map { $0.components(separatedBy: ": ").last ?? "" } ?? "the entry has no end line"
        return outcome
    }

    /// The crash of forum b8f7b45dab, made automatic: an app's `fossil sql`,
    /// asked 20 times as the Console asks it, gives the repository's project
    /// code every time. Fossil's own sql command, which answered it before,
    /// aborted Stone at about the 11th run.
    private func appSqlAnswers() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's fossil sql answers 20 times in a row")
        guard let repo = store.repos.first else {
            outcome.passed = nil
            outcome.detail = "no repositories on this phone"
            return outcome
        }
        let path = store.fileURL(for: repo).path
        let script = ".mode json\nSELECT value FROM config WHERE name='project-code';\n"
        let replies = await Task.detached { () -> [String] in
            (0..<20).map { _ in
                PluginHost.sql(["sql", "--readonly"], input: script, path: path)["output"] as? String ?? ""
            }
        }.value
        let code = PluginHost.projectCode(path)
        let right = replies.filter { !code.isEmpty && $0.contains(code) }.count
        outcome.passed = right == 20
        outcome.detail = "\(right) of 20 gave \(repo.name)'s project code"
        return outcome
    }

    /// The read-back that confirms an app's post reached the server
    /// (RepoStore.confirmAppPosts): the first repository with a server
    /// says it has the newest check-in this clone received from it, and
    /// lacks a made-up hash.
    private func serverConfirmsArtifacts() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "The server confirms a post it has and denies one it lacks")
        guard let repo = store.repos.first(where: { !($0.remoteURL ?? "").isEmpty && CredentialStore.password(for: $0.id) != nil }),
              let session = RemoteSession(remoteURL: repo.remoteURL ?? "", password: CredentialStore.password(for: repo.id)) else {
            outcome.passed = nil
            outcome.detail = "no repository with a server and a saved password on this phone"
            return outcome
        }
        let path = store.fileURL(for: repo).path
        guard let newest = FossilQuery.rows(path, "SELECT b.uuid FROM event e JOIN blob b ON b.rid=e.objid JOIN rcvfrom r ON r.rcvid=b.rcvid WHERE e.type='ci' AND r.ipaddr IS NOT NULL AND r.ipaddr<>'' ORDER BY e.mtime DESC LIMIT 1").first?.first else {
            outcome.passed = nil
            outcome.detail = "\(repo.name) has no check-in received from its server"
            return outcome
        }
        let madeUp = String(repeating: "0", count: 63) + "1"
        do {
            let has = try await session.hasArtifact(newest)
            let lacks = try await session.hasArtifact(madeUp)
            let push = await session.canCheckIn()
            outcome.passed = has && !lacks
            outcome.detail = "\(repo.name): has its newest check-in \(has), has a made-up hash \(lacks); may push \(push.map { String($0) } ?? "not said")"
        } catch {
            outcome.passed = false
            outcome.detail = "\(repo.name): \(error.localizedDescription)"
        }
        return outcome
    }

    /// ocx_host_v1 fossil chat_read (ollama docs/wasm-host.md#chat_read at
    /// c6dd160581): requests outside its terms are invalid; with no server
    /// it is unavailable; the cache keeps lines as written without
    /// deleted lines, deletion notices or attachments, discards answers
    /// for an old binding, drops its view on Fossil's error row, pages
    /// newest first with history_truncated per the contract; and the first
    /// repository with a server and saved password answers with all three
    /// fields or, for a login without Chat (C), denied.
    private func chatReadAnswers() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's chat_read answers from the phone's chat view, checked with the server each time")
        func code(_ r: [String: Any]) -> String? { (r["error"] as? [String: Any])?["code"] as? String }
        let local = PluginHost.Place(name: "chat-check", path: "/nonexistent.fossil", login: "stone", code: "")
        let host = PluginHost.Context(home: local, others: [])
        let bad: [[String: Any]] = [
            [:], ["n": 0], ["n": 501], ["n": -5], ["n": 1.5], ["n": true], ["n": "5"], ["n": 5.0],
            ["n": 5, "before": 0], ["n": 5, "before": -1], ["n": 5, "before": "9"], ["n": 5, "before": 2.5],
            ["n": 5, "extra": 1], ["n": 5, "repository": ""],
        ]
        let wrong = bad.filter { code(HostV1.fossil($0.merging(["operation": "chat_read"]) { a, _ in a }, host)) != "invalid" }
        let offline = code(HostV1.fossil(["operation": "chat_read", "n": 5], host)) == "unavailable"

        // The cache, on its own instance.
        let cache = ChatCache()
        let id = UUID()
        let remote = "https://run@example.org/repo"
        func answer(_ json: String) -> ChatPollAnswer { ChatPollAnswer.parse(Data(json.utf8))! }
        cache.bind(id, remote: remote, code: "abc")
        let g1 = cache.generation(id) ?? -1
        cache.record(answer(#"{"msgs":[{"msgid":10,"mtime":"2026-12-03T01:00:00Z","xfrom":"run","xmsg":"Reading b.cr","fsize":0},{"msgid":11,"mtime":"2026-12-03T01:00:01Z","xfrom":"run","xmsg":"","fsize":3,"fname":"x.txt","fmime":"text/plain"},{"msgid":12,"mtime":"2026-12-03T01:00:02Z","xfrom":"run","xmsg":"  Editing a.cr\n","fsize":0}]}"#),
                     repo: id, remote: remote, generation: g1, seed: true)
        cache.record(answer(#"{"msgs":[{"msgid":14,"mtime":"2026-12-03T01:00:04Z","xfrom":"run","xmsg":"","fsize":0,"mdel":10},{"msgid":15,"mtime":"2026-12-03T01:00:05Z","xfrom":"run","xmsg":"Done","fsize":0}]}"#),
                     repo: id, remote: remote, generation: g1)
        let entry = cache.entry(id)
        let ids = entry?.lines.map(\.id) ?? []
        let asWritten = entry?.lines.first?.text == "  Editing a.cr\n"
        let complete = entry.map { ChatCache.page($0, n: 5, before: nil) }
        let paged = entry.map { ChatCache.page($0, n: 1, before: 15) }
        var trimmedEntry = entry
        trimmedEntry?.trimmed = true
        let short = trimmedEntry.map { ChatCache.page($0, n: 5, before: nil) }
        let full = trimmedEntry.map { ChatCache.page($0, n: 2, before: nil) }
        let pages = complete?.lines.map(\.id) == [12, 15] && complete?.truncated == false
            && paged?.lines.map(\.id) == [12] && paged?.truncated == false
            && short?.truncated == true && full?.truncated == false
        let lastID = cache.lastID(id, remote: remote) == 15
        // A before= page's deletion notice (mdel 0, empty text) is no line,
        // and a full page of rows means older history may exist.
        let notice = answer(#"{"msgs":[{"msgid":9,"mtime":"2026-12-03T01:00:00Z","xfrom":"run","xmsg":"","fsize":0,"mdel":0}]}"#).raw.isEmpty
        // After a revocation an answer sent before it is discarded.
        cache.invalidate(id)
        cache.record(answer(#"{"msgs":[{"msgid":16,"mtime":"2026-12-03T01:00:06Z","xfrom":"run","xmsg":"stale","fsize":0}]}"#),
                     repo: id, remote: remote, generation: g1, seed: true)
        let revoked = cache.entry(id).map { $0.lines.isEmpty && !$0.seeded } ?? false
        // A new binding drops the view; an answer for the old one is discarded.
        let g2 = cache.generation(id) ?? -1
        cache.bind(id, remote: "https://other@example.org/repo")
        cache.record(answer(#"{"msgs":[{"msgid":16,"mtime":"2026-12-03T01:00:06Z","xfrom":"run","xmsg":"late","fsize":0}]}"#),
                     repo: id, remote: remote, generation: g2)
        let rebound = cache.entry(id).map { $0.lines.isEmpty && !$0.seeded && $0.code == "abc" } ?? false
        let g3 = cache.generation(id) ?? -1
        // Fossil's error row drops the view.
        cache.record(answer(#"{"msgs":[{"msgid":1,"mtime":"2026-12-03T01:00:00Z","xfrom":"a","xmsg":"b","fsize":0}]}"#),
                     repo: id, remote: "https://other@example.org/repo", generation: g3, seed: true)
        cache.record(answer(#"{"msgs":[{"isError":true,"xmsg":"no"}]}"#), repo: id, remote: "https://other@example.org/repo", generation: g3)
        let dropped = cache.entry(id).map { $0.lines.isEmpty && !$0.seeded } ?? false
        let cacheOK = ids == [12, 15] && asWritten && pages && lastID && notice && revoked && rebound && dropped

        var live = "no repository with a server and a saved password"
        var liveOK = true
        if let repo = store.repos.first(where: { !($0.remoteURL ?? "").isEmpty && CredentialStore.password(for: $0.id) != nil }) {
            let place = PluginHost.place(repo, store)
            ChatCache.shared.bind(repo.id, remote: place.remote, code: place.code)
            await ChatCache.shared.seed(repo)
            let context = PluginHost.Context(home: place, others: [])
            let started = Date()
            // On the apps' own queue, as a run calls it: chat_read waits
            // there for the server's answer.
            let reply: [String: Any] = await withCheckedContinuation { done in
                PluginHost.queue.async { done.resume(returning: HostV1.fossil(["operation": "chat_read", "n": 5], context)) }
            }
            let seconds = Date().timeIntervalSince(started)
            if let lines = reply["lines"] as? [[String: Any]] {
                let order = lines.compactMap { $0["id"] as? Int }
                liveOK = order == order.sorted() && seconds < 10 && reply["as_of"] is String
                    && reply["history_truncated"] is Bool && lines.count <= 5
                live = "\(repo.name): \(lines.count) lines in \(String(format: "%.1f", seconds)) s, as of \(reply["as_of"] ?? "?")"
            } else {
                liveOK = code(reply) == "denied"
                live = "\(repo.name): \(code(reply) ?? "no answer") (\((reply["error"] as? [String: Any])?["message"] ?? ""))"
            }
        }
        outcome.passed = wrong.isEmpty && offline && cacheOK && liveOK
        outcome.detail = "invalid requests refused \(bad.count - wrong.count) of \(bad.count); no server unavailable \(offline); cache \(cacheOK) (lines \(ids), pages \(pages), notice \(notice), revoked \(revoked), rebind \(rebound), error row \(dropped)); live: \(live)"
        return outcome
    }

    /// OCX's own cases for its message finder (ollama spec/ocx/messages_spec.cr,
    /// the envelope ones), run against Stone's port, so both hosts refuse
    /// the same post text (forum_post; ollama forum 3038d455df).
    private func ocxMessagesAgree() -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "Stone finds OCX messages in post text as OCX does")
        let code = "0123456789abcdef0123456789abcdef01234567"
        let run = #"{"ocx": 2, "to": "lab-1", "run": {"clone": "\#(code)", "objective": "Say hello.", "limits": {"wall": "30m"}, "process": {"user": "builder", "command": ["echo", "hello"], "env": {"PATH": "/usr/bin:/bin"}, "keep": {"stdout_when": "always"}}}}"#
        func post(_ json: String, _ opening: String = "```json") -> String {
            "Please build the board.\n\n\(opening)\n\(json)\n```\n\nThanks.\n"
        }
        var cases: [(String, Bool)] = [
            (post(run), true),
            (post(run, "```"), true),
            (post(run, "``` json "), true),
            ("Nothing to run here.\n", false),
            ("```sh\necho hi\n```\n\nThen:\n\n```json\n\(run)\n```\n", true),
            ("~~~\n```json\n\(run)\n```\n~~~\n", false),
            ("````\n```json\n\(run)\n```\n````\n", false),
            ("```json\n\(run)\n", true),
            ("```a`b\n```json\n\(run)\n```\n", true),
            (post(run, "```JSON"), false),
            (post(run, "```jsonc"), false),
            (post(run, "~~~json").replacingOccurrences(of: "\n```\n", with: "\n~~~\n"), false),
            (post(#"{"ocx": 2, "re": "abc", "stop": {}, "stop": {}}"#), false),
            (post(run.replacingOccurrences(of: #""wall": "30m""#, with: #""wall": "30m", "wall": "1h""#)), false),
            (post(#"{"ocx": 1, "kind": "stop", "login": "lab-1", "run": "abc"}"#), false),
            (post(#"{"re": "abc", "stop": {}}"#), false),
            (post(#"{"ocx": 2, "stop": {}} trailing"#), false),
            (post("not JSON at all"), false),
            (post("[1, 2]"), false),
            (post(#"{"ocx": 2, "to": "lab-1", "re": "abc"}"#), false),
            (post(#"{"ocx": 2, "re": "abc", "stop": {}, "note": {}}"#), false),
            (post(#"{"re": "abc", "ocx": 2, "to": 5, "stop": {"why": "late"}}"#), true),
            ("```json\n{\"note\": \"not a message\"}\n```\n\n```json\n{\"ocx\": 2, \"re\": \"abc\"}\n```\n\n```json\n{\"ocx\": 2, \"re\": \"abc\", \"stop\": {}}\n```\n", true),
        ]
        // Cases where a Swift port could miss what OCX finds, each run
        // through OCX's own find on x86-1 first.
        let stop = #"{"ocx": 2, "re": "a", "stop": {}}"#
        cases += [
            ("```json\r\n\(stop)\r\n```\r\n", true),
            ("```json\n" + #"{"ocx": 2, "re": "a", "stop": {"\u00e9": 1, "e\u0301": 2}}"# + "\n```\n", true),
            ("```json\n" + #"{"ocx": 2, "re": "a", "stop": {"n": 99999999999999999999}}"# + "\n```\n", true),
            ("```json\u{0C}\n\(stop)\n```\n", true),
            ("```a`\u{0301}\n```json\n\(stop)\n```\n", true),
            ("```json\n" + #"{"ocx": 2, "re": "a", "stop": {"s": "\ud800"}}"# + "\n```\n", false),
        ]
        for version in [#""2""#, "2.0", "1", "3", "null"] {
            cases.append((post(#"{"ocx": \#(version), "re": "abc", "stop": {}}"#), false))
        }
        for value in [#""yes""#, "[]", "1", "null"] {
            cases.append((post(#"{"ocx": 2, "re": "abc", "stop": \#(value)}"#), false))
        }
        let wrong = cases.enumerated().filter { OCXMessages.holdsMessage($0.element.0) != $0.element.1 }.map { $0.offset }
        outcome.passed = wrong.isEmpty
        outcome.detail = wrong.isEmpty ? "\(cases.count) of \(cases.count) cases agree" : "cases \(wrong) differ from OCX"
        return outcome
    }

    /// ocx_host_v1's fossil forum_post and markdown, as the Console will
    /// post inside Stone (ollama docs/wasm-host.md; received agreed in ollama
    /// forum fbf5a142e9): on a new repository with no server, a POST run
    /// starts a thread and replies in it, each found again in the forum
    /// under the hash given, received false; a GET run is refused; text
    /// holding an OCX message is invalid and writes nothing. Replies to a
    /// private post or in a private thread answer not_found and write
    /// nothing. Markdown renders a link.
    private func hostV1Writes() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's forum_post starts a thread and replies only on a POST, refuses OCX messages and replies to private posts or threads, and markdown renders")
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("v1-\(UUID().uuidString).fossil").path
        defer {
            AppPosts.clear(URL(fileURLWithPath: path).lastPathComponent)
            try? FileManager.default.removeItem(atPath: path)
        }
        _ = await FossilEngine.shared.run(["init", path])
        let place = PluginHost.Place(name: "v1-check", path: path, login: "stone", code: PluginHost.projectCode(path))
        let post = PluginHost.Context(home: place, others: [], writable: true)
        let get = PluginHost.Context(home: place, others: [], writable: false)
        let (summary, ok) = await Task.detached { () -> (String, Bool) in
            let thread = HostV1.fossil(["operation": "forum_post", "title": "Verify", "text": "First"], post)
            guard let first = thread["hash"] as? String else { return ("thread: \(thread)", false) }
            let reply = HostV1.fossil(["operation": "forum_post", "to": first, "text": "Second"], post)
            guard let second = reply["hash"] as? String else { return ("reply: \(reply)", false) }
            let refused = HostV1.fossil(["operation": "forum_post", "to": first, "text": "Third"], get)
            let message = "```json\n{\"ocx\": 2, \"re\": \"abc\", \"stop\": {}}\n```\n"
            let envelope = HostV1.fossil(["operation": "forum_post", "to": first, "text": message], post)
            let unknown = HostV1.fossil(["operation": "forum_delete", "text": "x"], post)
            // repository is a project code: a name is invalid, an unknown code not found.
            let byCode = HostV1.fossil(["operation": "markdown", "repository": place.code, "text": "x"], post)["html"] != nil
            let byName = HostV1.fossil(["operation": "markdown", "repository": place.name, "text": "x"], post)
            let byOther = HostV1.fossil(["operation": "markdown", "repository": String(repeating: "0", count: 40), "text": "x"], post)
            func code(_ r: [String: Any]) -> String? { (r["error"] as? [String: Any])?["code"] as? String }
            let scoped = byCode && code(byName) == "invalid" && code(byOther) == "not_found"
            let blank = HostV1.fossil(["operation": "forum_post", "title": "   ", "text": "x"], post)
            let html = HostV1.fossil(["operation": "markdown", "text": "A [link](https://example.com)"], post)["html"] as? String ?? ""
            let both = FossilQuery.rows(path, "SELECT count(*) FROM forumpost f JOIN blob b ON b.rid=f.fpid WHERE b.uuid IN ('\(first)','\(second)')")
            let found = both.first?.first == "2"
            let posts = FossilQuery.rows(path, "SELECT count(*) FROM event WHERE type='f'").first?.first ?? "?"
            let invalid = ((envelope["error"] as? [String: Any])?["code"] as? String) == "invalid" && posts == "2"
            let others = [unknown, blank].allSatisfy { (($0["error"] as? [String: Any])?["code"] as? String) == "invalid" }
            let unsent = (thread["received"] as? Bool) == false && (reply["received"] as? Bool) == false
            let denied = ((refused["error"] as? [String: Any])?["code"] as? String) == "denied"
            let rendered = html.contains("<a href=\"https://example.com\">link</a>")
            let sibling = HostV1.fossil(["operation": "forum_post", "to": first, "text": "Third"], post)
            guard let third = sibling["hash"] as? String else { return ("public reply: \(sibling)", false) }
            func forumCount() -> String? {
                FossilQuery.rows(path, "SELECT count(*) FROM event WHERE type='f'").first?.first
            }
            // Hold one reply while the root is public, then hold the root
            // and try both it and the reply that stayed public.
            for hash in [second, first] {
                let tag = FossilEngine.shared.runNow(["tag", "add", "--raw", "private", hash, "-R", path, "-U", place.login])
                guard tag.succeeded else { return ("tag private \(hash): \(tag.exitCode) \(tag.output)", false) }
                let held = FossilQuery.rows(path, """
                    SELECT uuid FROM blob JOIN private USING(rid)
                    WHERE uuid IN ('\(first)','\(second)','\(third)')
                    """).compactMap { $0.first }
                let expected = hash == second ? [second] : [second, first]
                guard Set(held) == Set(expected) else { return ("private posts: \(held), expected \(expected)", false) }
                let parents = hash == second ? [second] : [first, third]
                for parent in parents {
                    guard forumCount() == "3" else { return ("expected three forum posts before replying to \(parent)", false) }
                    let result = HostV1.fossil(["operation": "forum_post", "to": parent, "text": "Fourth"], post)
                    let failure = result["error"] as? [String: String]
                    let after = forumCount()
                    guard failure == ["code": "not_found", "message": "no forum post \(parent) here"], after == "3" else {
                        return ("reply to \(parent): \(result), posts \(after ?? "?")", false)
                    }
                }
            }
            return ("found \(found), received false \(unsent), GET refused \(denied), OCX message refused \(invalid) (posts \(posts)), private posts and threads refused without writing, unknown operation and blank title invalid \(others), repository by project code only \(scoped), markdown \(rendered)",
                    found && unsent && denied && invalid && others && scoped && rendered)
        }.value
        outcome.passed = ok
        outcome.detail = summary
        return outcome
    }
    /// A run that traps while answering a page's fetch answers with JSON
    /// {"error": why}, so the page can say why (ocx-console forum
    /// 8cde6f1077: "Couldn't post the message." with no cause).
    private func failedFetchSaysWhy() -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "A failed app run tells the page's fetch why, as JSON")
        let trapped = WasmRunner.Result(code: -1, output: "", error: "Exception: unreachable")
        let (status, headers, data) = PluginSchemeHandler.response(trapped, json: true, request: "POST /post")
        let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String ?? ""
        outcome.passed = status == 500 && headers["Content-Type"] == "application/json"
            && error.contains("POST /post") && error.contains("unreachable")
        outcome.detail = "\(status): \(error.isEmpty ? String(decoding: data.prefix(100), as: UTF8.self) : error)"
        return outcome
    }
    /// An app's binary page reaches the web view byte for byte: zero bytes
    /// and bytes that aren't UTF-8 included, as the Lab's compiler.wasm
    /// ("\0asm" first) needs (stone run 92e392368a: it arrived empty).
    private func binaryPageWhole() -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's binary page arrives byte for byte")
        let wasm = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0xFF, 0xFE, 0x80, 0x00])
        var output = Data("Status: 200 OK\r\nContent-Type: application/wasm\r\n\r\n".utf8)
        output.append(wasm)
        let run = WasmRunner.Result(code: 0, output: "", error: "", bytes: output)
        let (status, headers, page) = PluginSchemeHandler.response(run, request: "GET /book/lab/compiler.wasm")
        outcome.passed = status == 200 && headers["Content-Type"] == "application/wasm"
            && page == wasm && headers["Content-Length"] == String(wasm.count)
        outcome.detail = "\(status), \(page.count) of \(wasm.count) bytes" + (page == wasm ? ", the same" : ", different")
        return outcome
    }

    /// What the Lab needs from Stone's own scheme (stone run 92e392368a:
    /// "does the Lab's in-browser compiler run inside Stone?"). ocx-console's
    /// lab.html starts a classic Worker from the app's address, and its
    /// lab-worker.js fetches compiler.wasm beside itself, compiles and runs
    /// it (WebAssembly.compile, instantiate, and the synchronous Module), and
    /// uses crypto.getRandomValues; its Commit loads book/commit.js with a
    /// dynamic import(). This page does the same with a 41-byte add module
    /// and a one-line module, in a real web view, through PluginSchemeHandler.
    private func labWorkerRuns() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's page can start a Worker that fetches and runs wasm, and import a module, as the Lab does")
        let said = await LabWorkerProbe.run(seconds: 20)
        outcome.passed = said == LabWorkerProbe.expected
        outcome.detail = said
        return outcome
    }

    /// A full-screen app's way out (Jason, ocx-console ce5ff357ec): the page
    /// calls window.stone.menu() from an entry it labels itself, and Stone
    /// opens the app's menu. The page first tries to replace window.stone;
    /// the check passes only if Stone's own menu() still opens the menu.
    private func appMenuHook() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's page can open its menu with window.stone.menu(), and can't replace it")
        let said = await AppMenuProbe.run(seconds: 15)
        outcome.passed = said == AppMenuProbe.expected
        outcome.detail = said
        return outcome
    }

    /// Full screen is the app's choice (Jason, ocx-console 4c6d575fee: the
    /// Console's bar sat under the status bar): only a page with
    /// <meta name="stone-full-screen" content="on"> gets it. A page with just
    /// viewport-fit=cover, as every Console page has, keeps Stone's bars.
    private func fullScreenOptIn() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "Only an app page with <meta name=\"stone-full-screen\" content=\"on\"> gets the whole screen")
        let with = await AppMenuProbe.optIn(true, seconds: 15)
        let without = await AppMenuProbe.optIn(false, seconds: 15)
        outcome.passed = with == "on" && without == "off"
        outcome.detail = "with the meta: \(with); viewport-fit=cover alone: \(without)"
        return outcome
    }

    /// Unversioned files sync only for a repository whose app asks (The One
    /// Place, Dec 12: opt-in, never for all). The page's meta is read and
    /// window.stone.features says "uv-sync"; an app's run is told
    /// STONE_UV_SYNC and the last refusal; and Fossil's dry-run words for a
    /// login without y (2.26 xfer.c, seen against a local server on
    /// aarch64-1) are recognized, ordinary output not. Fossil can't sync
    /// unversioned files by name, so an opted-in repository brings all of
    /// them (Baseball Beagle's: 34 files, 24.1 MB on Dec 12, mostly
    /// releases/). A refused upload leaves the sync a success.
    private func uvSyncOptIn() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "Only an app page with <meta name=\"stone-uv-sync\" content=\"on\"> gets its unversioned files synced, and a refused upload is said")
        let with = await AppMenuProbe.uvOptIn(true, seconds: 15)
        let without = await AppMenuProbe.uvOptIn(false, seconds: 15)
        let pageOK = with == "uv-sync:on;menu,uv-sync" && without == "uv-sync:off;menu,uv-sync"

        let refusedText = "Sent:             143          1          0          0\n"
            + "Warning: uv-pull-only                                       \n"
            + "         Unable to push unversioned content because you lack\n"
            + "         sufficient permission on the server\n"
            + "Round-trips: 0   Artifacts sent: 0  received: 0\n"
        let quietText = "Round-trips: 1   Artifacts sent: 0  received: 0\n done, wire bytes sent: 349  received: 302  remote: localhost\n"
        let words = RepoStore.uvUploadRefused(refusedText) != nil && RepoStore.uvUploadRefused(quietText) == nil

        let on = PluginHost.Place(name: "uv-on", path: "/verify-uv-on.fossil", login: "stone-check", code: "")
        let off = PluginHost.Place(name: "uv-off", path: "/verify-uv-off.fossil", login: "stone-check", code: "")
        PluginHost.UVSyncState.shared.set(on.path, on: true, refused: "refused here")
        PluginHost.UVSyncState.shared.set(off.path, on: false, refused: nil)
        let envOn = PluginHost.environment(PluginHost.Context(home: on, others: []), method: "GET", path: "/", query: "", body: Data(), contentType: "")
        let envOff = PluginHost.environment(PluginHost.Context(home: off, others: []), method: "GET", path: "/", query: "", body: Data(), contentType: "")
        let envOK = envOn.contains("STONE_UV_SYNC=on") && envOn.contains("STONE_UV_SYNC_REFUSED=refused here")
            && envOff.contains("STONE_UV_SYNC=off") && !envOff.contains { $0.hasPrefix("STONE_UV_SYNC_REFUSED=") }

        // Only the upload is refused: the sync with Stone's words stays a success.
        let kept: Bool
        if case .success = RepoStore.status(forOutput: "Round-trips: 1   Artifacts sent: 0  received: 3\n\nUnversioned files pulled. "
                                            + (RepoStore.uvUploadRefused(refusedText) ?? "")) { kept = true } else { kept = false }

        outcome.passed = pageOK && words && envOK && kept
        outcome.detail = "with the meta: \(with); without: \(without); refusal words \(words ? "recognized" : "missed"); run environment \(envOK ? "ok" : "wrong"); sync with a refused upload \(kept ? "still a success" : "marked failed"); an opted-in repository brings all its unversioned files"
        return outcome
    }

    /// The host cache (ocx_host_v1 `cache`, stone run 92e392368a) keeps a
    /// download only when its SHA3-256 is the one asked for, and reads it
    /// back by range. The file: Stone's own ios/apps.pin at df2ac2fce4, a
    /// Fossil artifact, so its name is its SHA3-256 (1484 bytes, starting
    /// "# Stone's").
    private func hostCacheChecks() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "The host cache keeps a file only when its size and SHA3 match, reads it by range, and scopes it to its app")
        let good = "1e04921062249f14357c030322dac4c04f2b17dd5bfc5bf663205f433bc7f786"
        let bad = String(good.dropLast()) + "0"
        let url = "https://ollama.openbeagle.org/stone/raw/\(good)"
        let post = PluginHost.Context(home: nil, others: [], writable: true, app: "verify-cache")
        let page = PluginHost.Context(home: nil, others: [], writable: false, app: "verify-cache")
        let stranger = PluginHost.Context(home: nil, others: [], writable: false, app: "verify-other")
        _ = HostCache.answer(["operation": "drop", "sha3": good], post)
        _ = HostCache.answer(["operation": "drop", "sha3": bad], post)
        let leftover = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var cutShort = false
        do {
            defer { try? FileManager.default.removeItem(at: leftover) }
            let journal = #"""
            {"op":"+","kind":"get","key":"\#(bad)","size":1484,"url":"\#(url)"}
            {"op":"+","kind":"get","key":"\#(good)","size":1484,"url":"\#(url)"}
            {"op":"-","key":"\#(good)"}

            """#
            try Data(journal.utf8).write(to: leftover, options: .atomic)
            HostCache.loadLeftovers(from: leftover, log: false)
            let status = HostCache.status(bad)
            let emptied = try Data(contentsOf: leftover).isEmpty
            cutShort = emptied && HostCache.status(good)["state"] as? String == "absent"
                && status["state"] as? String == "failed"
                && status["message"] as? String == "Stone closed before finishing it"
        } catch {
            outcome.passed = false
            outcome.detail = "Couldn't write the unfinished get: \(error)"
            return outcome
        }
        _ = HostCache.answer(["operation": "drop", "sha3": bad], post)
        let refused = HostCache.answer(["operation": "get", "sha3": good, "url": url, "size": 1484], page)
        let getNeedsPost = (refused["error"] as? [String: Any])?["code"] as? String == "denied"
        _ = HostCache.answer(["operation": "get", "sha3": good, "url": url, "size": 1484], post)
        _ = HostCache.answer(["operation": "get", "sha3": bad, "url": url, "size": 1484], post)
        var goodState = "", badState = "", badMessage = ""
        for _ in 0..<60 {
            goodState = HostCache.answer(["operation": "status", "sha3": good], page)["state"] as? String ?? ""
            let b = HostCache.answer(["operation": "status", "sha3": bad], page)
            badState = b["state"] as? String ?? ""
            badMessage = b["message"] as? String ?? ""
            if goodState != "fetching", badState != "fetching" { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let read = HostCache.answer(["operation": "read", "sha3": good, "offset": 2, "length": 5], page)
        let text = (read["data"] as? String).flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let missing = HostCache.answer(["operation": "read", "sha3": bad, "offset": 0, "length": 1], page)
        let notCached = (missing["error"] as? [String: Any])?["code"] as? String == "not_cached"
        let other = HostCache.answer(["operation": "read", "sha3": good, "offset": 0, "length": 1], stranger)
        let scoped = (other["error"] as? [String: Any])?["code"] as? String == "not_cached"
        // What media play uses for a cached file: a link with the extension AVPlayer needs.
        let link = HostCache.playable(good, app: "verify-cache", name: "episode.mp3", type: "audio/mpeg")
        let linked = link.map { $0.pathExtension == "mp3" && FileManager.default.contentsEqual(atPath: $0.path, andPath: HostCache.file(good).path) } ?? false
        _ = HostCache.answer(["operation": "drop", "sha3": good], post)
        _ = HostCache.answer(["operation": "drop", "sha3": bad], post)
        let unlinked = link.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        // add: the same file with no hash given; the host names it by its SHA3.
        var added: [String: Any] = [:]
        for _ in 0..<60 {
            added = HostCache.answer(["operation": "add", "url": url], post)
            if added["state"] as? String != "fetching" { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let addNamed = added["state"] as? String == "cached" && added["sha3"] as? String == good
        _ = HostCache.answer(["operation": "drop", "sha3": good], post)
        outcome.passed = goodState == "cached" && text == "Stone" && badState == "failed" && notCached
            && scoped && getNeedsPost && linked && unlinked && addNamed && cutShort
        outcome.detail = "match: \(goodState), read \"\(text)\"; mismatch: \(badState) \(badMessage.prefix(60))"
            + (notCached ? "" : "; a read of the refused file didn't say not_cached")
            + (scoped ? "" : "; another app could read it") + (getNeedsPost ? "" : "; get went ahead without a POST")
            + (linked ? "; playable as .mp3" : "; no playable link") + (unlinked ? "" : "; drop left the link")
            + (cutShort ? "" : "; the unfinished get didn't report that Stone closed")
            + (addNamed ? "; add named it by its SHA3" : "; add gave \(added["state"] ?? "nothing") \(added["sha3"] ?? added["error"] ?? "")")
        return outcome
    }
    /// ocx_host_v1 fetch (the draft's, wasm-host.md#fetch) brings a body
    /// whole as base64, binary or not, and refuses local destinations in any
    /// spelling. The file: Stone's own apps.pin artifact, 1484 bytes.
    private func hostV1FetchChecks() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app's v1 fetch brings bytes whole and refuses local addresses")
        let url = "https://ollama.openbeagle.org/stone/raw/1e04921062249f14357c030322dac4c04f2b17dd5bfc5bf663205f433bc7f786"
        let (got, refusals) = await Task.detached { () -> ([String: Any], [String]) in
            let got = HostV1Calls.fetch(["url": url])
            let refusals = ["https://127.1/", "https://0x7f.0.0.1/", "https://localhost./", "http://example.com/", "https://u:p@example.com/"]
                .filter { ((HostV1Calls.fetch(["url": $0])["error"] as? [String: Any])?["code"] as? String) != "denied" }
            return (got, refusals)
        }.value
        let body = (got["base64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        let whole = got["status"] as? Int == 200 && body.count == 1484 && String(decoding: body.prefix(8), as: UTF8.self) == "# Stone'"
        outcome.passed = whole && refusals.isEmpty
        outcome.detail = "status \(got["status"] ?? got["error"] ?? "none"), \(body.count) bytes"
            + (refusals.isEmpty ? "; local and plain-http addresses refused" : "; not refused: \(refusals)")
        return outcome
    }
    /// Only listed Fossil commands and options reach Fossil from an app
    /// (PluginHost.refusal): shell, json, other commands, -R, "--", other
    /// logins and paths outside the app's file are refused; what the
    /// Console uses passes. Checked on the rule itself, so nothing risky
    /// runs, plus one call through PluginHost.fossil whose command only
    /// prints help if a build lets it through.
    private func appFossilAllowed() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app runs only the Fossil commands and options Stone lists")
        let login = "stone-check"
        let refused: [[String]] = [
            ["shell"], ["she"], ["json", "query", "--sql", "DELETE FROM event RETURNING objid"], ["j", "query"],
            ["ui"], ["server"], ["timeline"], ["uv", "sync"], ["tag", "list"],
            ["sha3sum", "-R", "/x", "{file}"], ["sql", "-R", "/x"], ["uv", "list", "--"], ["sql", "--chdir", "/"],
            ["sha3sum", "-U", "someone", "{file}"], ["tag", "add", "--user", "someone", "a", "b"], ["sql", "-args", "f"],
            ["uv", "add", "/etc/hosts", "--as", "x"], ["sha3sum", "/etc/hosts"], ["uv", "add", "{file}", "--as=x"],
            ["uv", "list", "--as", "--vfs", "unix-none"], ["uv", "cat", "--as", "--chdir", "/"],
            ["uv", "add", "{file}", "--as", "--vfs"], ["tag", "add", "--raw", "comment", "abc", "new"],
            ["tag", "cancel", "--raw", "sym-trunk", "abc"], ["uv", "a", "{file}", "--as", "x"],
            // Tickets: only the media record fields, a full id, pairs.
            ["ticket", "add", "private_contact", "x"], ["ticket", "set", "abc", "title", "t"],
            ["ticket", "set", String(repeating: "a", count: 40), "username", "x"], ["ticket", "add", "title"],
            ["ticket", "add", "title", "t", "--uuid-override", "abc"], ["ticket", "list"], ["ticket", "history", "abc"],
            ["ticket", "set", String(repeating: "a", count: 40), "title", "-x"],
            // --glob: uv ls only, with a value that isn't an option.
            ["uv", "list", "--glob", "events/*"], ["uv", "cat", "--glob", "events/*"], ["sql", "--glob", "x"],
            ["uv", "add", "{file}", "--as", "x", "--glob", "x"], ["uv", "ls", "--glob", "--vfs"],
            ["uv", "ls", "--glob"], ["uv", "ls", "--glob=events/*"],
            ["uv", "ls", "--all=x"], ["uv", "ls", "-a"], ["uv", "ls", "-l"],
            // Even the signing login: Stone adds -U, and Fossil refuses two.
            ["tag", "add", "--raw", "console-name", "abc", "name", "--user", login],
            ["tag", "cancel", "--raw", "console-name", "abc", "-U", login], ["uv", "list", "-U", login],
        ]
        let allowed: [[String]] = [
            ["sql", "--readonly"], ["sq"], ["test-markdown-render", "--safe", "-"], ["sha3sum", "{file}"],
            ["uv", "add", "{file}", "--as", "images/x.png"], ["uv", "list"], ["uv", "cat", "images/x.png"],
            ["tag", "add", "--raw", "console-name", "abc", "name"],
            ["tag", "cancel", "--raw", "console-name", "abc"],
            ["uv", "ls", "--all"], ["uv", "ls", "--all", "--glob", "images/*"],
            // stone-media's three forms.
            ["ticket", "add", "type", "Media", "status", "Open", "title", "T", "comment", "guid: x",
             "--uuid-override", String(repeating: "b", count: 40), "-q"],
            ["ticket", "set", String(repeating: "b", count: 40), "title", "T", "comment", "guid: x", "-q"],
            ["ticket", "set", String(repeating: "b", count: 40), "+icomment", "sha3: " + String(repeating: "c", count: 64), "-q"],
            // Airport Game's event log, as f112 calls it (event_log.cr).
            ["uv", "ls", "--glob", "events/*"],
            ["uv", "cat", "events/00000001-0a1b2c3d.json", "events/00000002-4e5f6a7b.json"],
            ["uv", "add", "{file}", "--as", "events/00000003-8c9d0e1f.json"],
        ]
        let letThrough = refused.filter { PluginHost.refusal($0, login: login) == nil }
        let stopped = allowed.filter { PluginHost.refusal($0, login: login) != nil }
        let place = PluginHost.Place(name: "allowed-check", path: "/nonexistent.fossil", login: login, code: "")
        let context = PluginHost.Context(home: place, others: [])
        // sha3sum of "abc" through the host, as the Console names an image.
        let (through, onGet, sum) = await Task.detached { () -> (String, String, String) in
            let shell = PluginHost.fossil(["args": ["shell", "--help"]], context)["error"] as? String ?? ""
            let write = PluginHost.fossil(["args": ["uv", "add", "{file}", "--as", "x"], "file": "YWJj"], context)["error"] as? String ?? ""
            let hashed = PluginHost.fossil(["args": ["sha3sum", "{file}"], "file": "YWJj"], context)
            return (shell, write, (hashed["output"] as? String ?? "") + (hashed["error"] as? String ?? ""))
        }.value
        let hashOK = sum.hasPrefix("3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532")
        let endToEnd = through.hasPrefix("Stone doesn't let an app run fossil shell")
            && onGet.contains("runs only for a POST") && hashOK
        outcome.passed = letThrough.isEmpty && stopped.isEmpty && endToEnd
        outcome.detail = "refused \(refused.count - letThrough.count) of \(refused.count)"
            + (letThrough.isEmpty ? "" : " (let through: \(letThrough.map { $0.joined(separator: " ") }))")
            + "; allowed \(allowed.count - stopped.count) of \(allowed.count)"
            + (stopped.isEmpty ? "" : " (stopped: \(stopped.map { $0.joined(separator: " ") }))")
            + "; through the host: shell refused \(through.hasPrefix("Stone doesn't let an app run fossil shell")), uv add on a GET refused \(onGet.contains("runs only for a POST")), sha3sum \(hashOK ? "right" : "gave \(sum.prefix(80))")"
        return outcome
    }

    /// The Console's way of reading a post (forum b8f7b45dab, its 500): the
    /// text by Fossil's content() through the app reader, then rendered by
    /// `fossil test-markdown-render --safe -` with the text as input.
    private func appReadsPost() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "An app reads an artifact with content(), renders Markdown it passes as input, and can't put an option first")
        guard let repo = store.repos.first else {
            outcome.passed = nil
            outcome.detail = "no repositories on this phone"
            return outcome
        }
        let place = PluginHost.place(repo, store)
        let context = PluginHost.Context(home: place, others: [])
        let script = ".mode json\nSELECT CAST(content(uuid) AS TEXT) AS c FROM blob WHERE rid=(SELECT objid FROM event WHERE type='ci' ORDER BY (objid IN (SELECT rid FROM delta)) DESC, mtime DESC LIMIT 1);\n"
        let (read, html, error, optionsRefused, cellsOK) = await Task.detached { () -> (String, String, String, Bool, Bool) in
            func query(_ sql: String) -> [[String]]? {
                guard let data = try? JSONSerialization.data(withJSONObject: ["sql": sql]),
                      let request = String(data: data, encoding: .utf8) else { return nil }
                guard let reply = PluginHost.answer(Unmanaged.passUnretained(context).toOpaque(), "query", request) else { return nil }
                defer { free(reply) }
                guard let object = try? JSONSerialization.jsonObject(with: Data(String(cString: reply).utf8)),
                      let fields = object as? [String: Any] else { return nil }
                return fields["rows"] as? [[String]]
            }
            let cells = query("SELECT 'a'||char(31)||'b', 'c'||char(30)||'d', CAST(x'410042' AS TEXT), ''")
            let cellsOK = cells == [["a\u{1F}b", "c\u{1E}d", "A\u{0}B", ""]]
                && query("SELECT char(29) UNION ALL SELECT '' UNION ALL SELECT NULL") == [["\u{1D}"], [""], [""]]
            let read = PluginHost.sql(["sql", "--readonly"], input: script, path: place.path)
            let render = PluginHost.fossil(["args": ["test-markdown-render", "--safe", "-"],
                                            "input": "A [link](https://example.com)\n", "repository": place.name], context)
            // An option before the command is refused (Fossil reads global
            // options there, so "--utc sql" reached its own sql). Harmless
            // commands, in case a build lets them through.
            let leading: [[String]] = [["--utc", "version"], ["--localtime", "version"], ["-U", "x", "version"], ["-"]]
            let refused = leading.allSatisfy {
                (PluginHost.fossil(["args": $0, "repository": place.name], context)["error"] as? String) == "The command comes first, before any option."
            }
            return ((read["output"] as? String ?? "") + (read["error"] as? String ?? ""),
                    render["output"] as? String ?? "", render["error"] as? String ?? "", refused, cellsOK)
        }.value
        let readOK = read.contains("D 20") && read.contains("Z ")
        let renderOK = html.contains("<a href=\"https://example.com\">link</a>")
        outcome.passed = readOK && renderOK && optionsRefused && cellsOK
        outcome.detail = (readOK ? "content() read a check-in of \(repo.name)" : "content() gave: \(read.prefix(120))")
            + "; " + (renderOK ? "the Markdown rendered" : "the render gave: \((error.isEmpty ? html : error).prefix(120))")
            + "; options before the command refused \(optionsRefused); query cells preserved \(cellsOK)"
        return outcome
    }

    /// The One Place's review of send-first: a sync started inside a post's
    /// save on the same thread would wait for that save forever. It must be
    /// refused at once, plainly, and noted in the Hang Log; a sync on another
    /// thread is not affected by this thread's write.
    private func syncInsideWriteRefused() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "A sync started inside a post's save is refused at once, not left waiting")
        let before = HangLog.shared.text()
        let (code, output, seconds) = await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, String, TimeInterval), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let started = Date()
                FossilGate.shared.enterWrite(nil)
                let result = FossilEngine.shared.runNow(["sync", "http://127.0.0.1:9/none", "-R", "/nonexistent.fossil"])
                FossilGate.shared.leaveWrite()
                continuation.resume(returning: (result.exitCode, result.output, Date().timeIntervalSince(started)))
            }
        }
        let added = String(HangLog.shared.text().dropFirst(before.count))
        let refused = code == -1 && output.hasPrefix("Stone refused to start fossil sync")
        let logged = added.contains("Stone refused to start fossil sync")
        let noURL = !output.contains("127.0.0.1") && !added.contains("127.0.0.1")
        outcome.passed = refused && logged && noURL && seconds < 2
        outcome.detail = "refused \(refused), logged \(logged), no address shown \(noURL), in \(String(format: "%.2f", seconds)) s"
        return outcome
    }

    /// The stuck syncs of forum bf03cfb54e, made automatic: a sync against
    /// a server that takes the connection and never answers ends at the
    /// bridge's idle limit (3 s here, 60 s for real syncs), shows as a
    /// failure saying why, and is noted in the Hang Log.
    private func stalledSyncEnds() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "A sync or uv sync whose server never answers ends within 10 s and is noted in the Hang Log")
        var port: Int32 = 0
        let fd = stone_fossil_silent_listener(&port)
        guard fd >= 0 else {
            outcome.passed = false
            outcome.detail = "couldn't open a server that never answers"
            return outcome
        }
        defer { close(fd) }
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify-stall-\(UUID().uuidString).fossil").path
        defer { try? FileManager.default.removeItem(atPath: repo) }
        _ = await FossilEngine.shared.run(["init", repo])
        let before = HangLog.shared.text()
        let started = Date()
        let result = await FossilEngine.shared.run(["sync", "http://stone:x@127.0.0.1:\(port)/", "-R", repo], idleLimit: 3)
        let seconds = Date().timeIntervalSince(started)
        RepoStore.logStall("sync of Verify's silent server", result)
        let after = HangLog.shared.text()
        let added = after.hasPrefix(before) ? String(after.dropFirst(before.count)) : after
        var shownWithReason = false
        // A sync with no round-trip fails in RepoStore.runSync, whose
        // error RepoStore.status(for:) turns into what the icon shows.
        let failed = !result.succeeded || RepoStore.detectConnectionFailure(result.output) != nil
        if failed, case .failure(let reason) = RepoStore.status(for: RepoStore.StoreError.fossil(result.output)) {
            shownWithReason = reason.hasPrefix("Stone ended this sync:")
        }
        // uv sync holds the same lock, so it must end the same way (Dec 20:
        // an unwatched one could hold every later Fossil call, a reply too).
        let uvStarted = Date()
        let uv = await FossilEngine.shared.run(["uv", "sync", "http://stone:x@127.0.0.1:\(port)/", "-R", repo], idleLimit: 3)
        let uvSeconds = Date().timeIntervalSince(uvStarted)
        let uvEnded = uvSeconds < 10 && RepoStore.detectStall(uv.output) != nil
        outcome.passed = seconds < 10 && shownWithReason
            && added.contains("Verify's silent server") && uvEnded
        var detail = String(format: "%.1f s: ", seconds)
        detail += RepoStore.detectStall(result.output) ?? ("no stall line; " + String(result.output.suffix(80)))
        detail += String(format: "; uv sync %.1f s: ", uvSeconds)
            + (RepoStore.detectStall(uv.output) ?? ("no stall line; " + String(uv.output.suffix(80))))
        outcome.detail = detail
        return outcome
    }

    private func replyBeforeNextSync() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "A reply waits for one sync and goes before the next", passed: false)
        var port: Int32 = 0
        let fd = stone_fossil_silent_listener(&port)
        guard fd >= 0 else {
            outcome.detail = "Couldn't open the silent server."
            return outcome
        }
        defer { close(fd) }
        let title = "reply-\(UUID())"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(title)
        let repo = dir.appendingPathComponent("sync-\(UUID()).fossil")
        let local = dir.appendingPathComponent("\(title).fossil")
        let engine = FossilEngine.shared
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer {
                AppPosts.clear(local.lastPathComponent)
                try? FileManager.default.removeItem(at: dir)
            }
            for file in [repo, local] {
                let result = await engine.run(["init", file.path])
                guard result.succeeded else {
                    outcome.detail = result.output
                    return outcome
                }
            }
            let root = ConversationArtifact.forumThread(title: title, user: "stone", body: "First")
            let hash = try await ConversationWriter.store(root, kind: .thread, fossilPath: local.path)
            let id = ConversationID(repoID: UUID(), kind: .thread, key: hash)
            let latest = ConversationPost(hash: hash, author: "stone", mtime: 0, body: "First",
                                          mimetype: "text/x-markdown", inReplyTo: nil)
            let progress = ReplyProgress(title: title, names: [repo.lastPathComponent: "Silent server"])
            let args = ["sync", "http://stone:x@127.0.0.1:\(port)/", "-R", repo.path]
            let first = Task { await engine.run(args, idleLimit: 7) }
            let deadline = Date().addingTimeInterval(4)
            while FossilHolder.current?.file != repo.lastPathComponent && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            let reply = Task {
                try await ConversationWriter.reply(in: id, to: nil, latest: latest, login: "stone",
                                                   body: "Second", fossilPath: local.path, progress: progress)
            }
            while !progress.isWaiting && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            let holder = FossilHolder.current
            let observed = progress.isWaiting && holder?.verb == "sync"
                && holder?.file == repo.lastPathComponent && (holder?.since ?? .distantFuture) <= Date()
                && progress.status.contains("Waiting for the sync of Silent server to finish")
            // Compete from outside the actor so its queue can't enforce the order for us.
            let second: (competing: Bool, wroteFirst: Bool, result: FossilEngine.CommandResult) =
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let competing = progress.isWaiting
                        var wroteFirst = false
                        let result = engine.runNow(args, idleLimit: 2) {
                            wroteFirst = progress.hasFinished
                        }
                        continuation.resume(returning: (competing, wroteFirst, result))
                    }
                }
            let stalled = await first.value
            _ = try await reply.value
            let lines = HangLog.shared.text().components(separatedBy: "\n").filter {
                $0.contains("A reply in \(title) waited") && $0.contains("behind sync of Silent server.")
            }
            let bothStalled = RepoStore.detectStall(stalled.output) != nil
                && RepoStore.detectStall(second.result.output) != nil
            outcome.passed = observed && second.competing && second.wroteFirst && bothStalled && lines.count == 1
            outcome.detail = "Saw holder \(observed), competing sync \(second.competing), wrote first \(second.wroteFirst), both stalled \(bothStalled), wait entries \(lines.count)."
        } catch {
            outcome.detail = error.localizedDescription
        }
        return outcome
    }

    private func extraRemoteSyncs() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "Extra remote syncs")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("verify-remotes-\(UUID())")
        let source = dir.appendingPathComponent("source.fossil")
        let clone = dir.appendingPathComponent("clone.fossil")
        let wiki = dir.appendingPathComponent("wiki.txt")
        let engine = FossilEngine.shared
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "Extra remote verification.\n".write(to: wiki, atomically: true, encoding: .utf8)
            for args in [["init", source.path, "--admin-user", "stone"],
                         ["clone", source.absoluteString, clone.path],
                         ["wiki", "create", "Extra Remote Verify", wiki.path, "-R", source.path, "--user", "stone"]] {
                let result = await engine.run(args)
                guard result.succeeded else { throw RepoStore.StoreError.fossil(result.output) }
            }
            let rows = try FossilQuery.read(source.path, "SELECT uuid, CAST(content(uuid) AS TEXT) FROM blob JOIN event ON rid=objid WHERE type='w'").get()
            guard let artifact = rows.first, artifact.count == 2 else {
                throw RepoStore.StoreError.remote("Couldn't read the test artifact.")
            }
            let hash = artifact[0]
            let query = "SELECT uuid FROM blob WHERE uuid=" + FossilQuery.quote(hash)
            let before = FossilQuery.rows(clone.path, query)
            let defaultQuery = "SELECT value FROM config WHERE name='last-sync-url'"
            let originalDefault = FossilQuery.rows(clone.path, defaultQuery)

            // File sync spawns Fossil, and Stone's browser server shares the
            // client's Fossil lock. Serve the source repo's artifact as an
            // xfer response on an independent loopback listener instead.
            let payload = "file \(hash) \(artifact[1].utf8.count)\n" + artifact[1]
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            defer { listener.cancel() }
            let port = try await withCheckedThrowingContinuation { (ready: CheckedContinuation<NWEndpoint.Port, Error>) in
                let queue = DispatchQueue(label: "stone.verify.remotes")
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        if let port = listener.port { ready.resume(returning: port) }
                        else { ready.resume(throwing: FossilEngine.EngineError.serverFailed) }
                    case .failed(let error), .waiting(let error):
                        listener.stateUpdateHandler = nil
                        ready.resume(throwing: error)
                    default: break
                    }
                }
                listener.newConnectionHandler = { connection in
                    connection.start(queue: queue)
                    Self.serveVerifyRemote(connection, payload: payload)
                }
                listener.start(queue: queue)
            }

            let base = "http://127.0.0.1:\(port.rawValue)"
            let url = base + "/extra"
            try await store.addExtraRemote(name: "verify", url: url, at: clone.path)
            let listed = try await store.extraRemotes(at: clone.path)
            let main = RepoRemoteSyncResult(name: "Main remote", status: .success(sent: 0, received: 0))
            let result = await store.syncExtraRemotes(at: clone.path, verb: "pull", mainURL: base + "/main",
                                                      password: nil, main: main)
            let arrived = FossilQuery.rows(clone.path, query) == [[hash]]
            let defaultKept = !originalDefault.isEmpty && FossilQuery.rows(clone.path, defaultQuery) == originalDefault
            try await store.deleteExtraRemote(name: "verify", at: clone.path)
            let remaining = try await store.extraRemotes(at: clone.path)
            outcome.passed = listed == [.init(name: "verify", url: url)] && before.isEmpty && arrived && defaultKept
                && remaining.isEmpty && result.received == 1 && result.listFailure == nil
                && result.remotes.map(\.name) == [main.name, "verify"]
                && result.remotes.allSatisfy({ $0.status.failureReason == nil })
                && result.log.contains("Main remote (second pass)")
            outcome.detail = outcome.passed == true ? "Added and removed the remote, transferred its artifact, and kept the default URL." : result.log
        } catch {
            outcome.passed = false
            outcome.detail = error.localizedDescription
        }
        return outcome
    }

    private nonisolated static func serveVerifyRemote(_ connection: NWConnection, payload: String,
                                                      request: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, finished, error in
            guard let data, error == nil else { connection.cancel(); return }
            let request = request + data
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: request[..<end.lowerBound], as: UTF8.self)
                let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }
                if let length, request.count - end.upperBound >= length {
                    let body = header.hasPrefix("POST /extra ") ? payload : "# No more artifacts\n"
                    let reply = "HTTP/1.0 200 OK\r\nConnection: close\r\nContent-Type: application/x-fossil-debug\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
                    connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
            }
            if finished || request.count >= 65536 { connection.cancel() }
            else { Self.serveVerifyRemote(connection, payload: payload, request: request) }
        }
    }

    @MainActor
    private func fourAppRequests() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "Four app requests at once: time in line and loading")
        guard let app = PluginHost.apps.first(where: { $0.name == "console" }) else {
            outcome.detail = "Skipped because Console isn't bundled in this build"
            return outcome
        }
        guard let module = PluginHost.module(app) else {
            outcome.passed = false
            outcome.detail = "Console's app.wasm doesn't match release.txt's sha256"
            return outcome
        }
        let context = PluginHost.context(app, store)
        HangLog.doing("Verify This Build: starting four Console requests at once")
        await Task.detached { stone_wasm_drop_loaded() }.value
        let before = try? footprint()
        let results = await withTaskGroup(of: WasmRunner.Result.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await PluginHost.run(module, context, method: "GET", path: "/", query: "",
                                         body: Data(), contentType: "")
                }
            }
            var replies: [WasmRunner.Result] = []
            for await reply in group { replies.append(reply) }
            return replies
        }
        let after = try? footprint()
        outcome.passed = results.count == 4 && results.allSatisfy { $0.code == 0 && !$0.bytes.isEmpty }
        outcome.detail = results.enumerated().map { index, result in
            let timing = "\(Int(result.queueMS)) ms in line, Fossil read \(Int(result.fossilMS)) ms, loaded in \(Int(result.times.load_ms)) ms, ran in \(Int(result.times.main_ms)) ms"
            let answered = result.code == 0 && !result.bytes.isEmpty
            return "\(index + 1): \(timing)" + (answered ? "" : " (no answer)")
        }.joined(separator: "; ")
        if let before, let after {
            outcome.detail += "; footprint \(before / 1_048_576) MB before, \(after / 1_048_576) MB after"
        } else {
            outcome.detail += "; memory footprint unavailable"
        }
        HangLog.doing("Verify This Build: four Console requests finished. \(outcome.detail)")
        return outcome
    }

    /// Hand check 11's question, made automatic for every bundled app: its
    /// module matches the sha256 in its release.txt, runs a GET of its
    /// front page through PluginHost (as the Apps list's Open does) within
    /// 5 s, exits 0 and returns a page. Hello's page must also say
    /// "WebAssembly runs in Stone". The app's switch isn't needed or
    /// changed. Asked for on stone forum 212c1ae20d: routine hand steps
    /// end (maintainer, Nov 19).
    private func appsRun() async -> [VerifyOutcome] {
        guard !PluginHost.apps.isEmpty else {
            return [VerifyOutcome(name: "Bundled apps run", passed: false, detail: "no apps in this build")]
        }
        var outcomes: [VerifyOutcome] = []
        for app in PluginHost.apps {
            var outcome = VerifyOutcome(name: "\(app.title) runs and shows its page within 5 s")
            guard let module = PluginHost.module(app) else {
                outcome.passed = false
                outcome.detail = "app.wasm doesn't match release.txt's sha256"
                outcomes.append(outcome)
                continue
            }
            let context = PluginHost.context(app, store)
            outcomes.append(projectFound(app, context))
            outcomes.append(sameNameDoesNotStandIn(app))
            outcomes.append(fossilEnvironment(app, context))
            outcomes.append(await chatWaitAnswers(app, context))
            outcomes.append(projectsGiveAddresses(app, context))
            let started = Date()
            let result = await PluginHost.run(module, context, method: "GET", query: "", body: Data(), contentType: "")
            let seconds = Date().timeIntervalSince(started)
            let page = result.body
            let status = PluginSchemeHandler.response(result).0
            let saysHello = app.name != "hello" || page.contains("WebAssembly runs in Stone")
            // A 4xx or 5xx page is the app refusing or failing, even at exit 0:
            // the Console's 404 "serves only the ocx-console repository" passed.
            outcome.passed = result.code == 0 && status < 400 && !page.isEmpty && saysHello && seconds < 5
            var detail = result.code == 0 ? "" : "exit \(result.code) \(result.error.prefix(80)); "
            if status >= 400 { detail += "status \(status): \(page.prefix(80)); " }
            detail += "\(page.utf8.count) bytes in " + String(format: "%.2f", seconds) + " s"
            if !saysHello { detail += "; no \"WebAssembly runs in Stone\"" }
            outcome.detail = detail
            outcomes.append(outcome)
        }
        return outcomes
    }

    /// An app's run reaches its project's repository: the one clone whose
    /// Fossil project code is the app's (maintainer, on fcb993b50a; stone
    /// forum a12d40ff97).
    private func projectFound(_ app: PluginHost.App, _ context: PluginHost.Context) -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "\(app.title) finds its project, \(app.project), by project code")
        let clones = store.repos.filter { PluginHost.projectCode(store.fileURL(for: $0).path) == app.projectCode }
        guard !clones.isEmpty else {
            outcome.passed = nil
            outcome.detail = "no clone with code \(app.projectCode.prefix(10)) on this phone"
            return outcome
        }
        outcome.passed = context.home?.code == app.projectCode
        outcome.detail = context.home.map { "\($0.name), signed in as \($0.login)" }
            ?? "\(clones.count) clones have its code, and the run got none"
        return outcome
    }

    /// Names never pick an app's repository: given a repository with the
    /// app's label but another project code, listed first, and one with
    /// another label but the app's code, the app gets the second; given
    /// two with its code, it gets none. Matching by name, as Stone did
    /// until this check, gives the first.
    private func sameNameDoesNotStandIn(_ app: PluginHost.App) -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "\(app.title): a same-named repository with another project code doesn't stand in")
        let impostor = PluginHost.Place(name: app.project, path: "/impostor", login: "", code: String(repeating: "0", count: 40))
        let genuine = PluginHost.Place(name: "renamed", path: "/genuine", login: "", code: app.projectCode)
        let twin = PluginHost.Place(name: "twin", path: "/twin", login: "", code: app.projectCode)
        let picked = PluginHost.context(app, [impostor, genuine]).home?.path
        let ambiguous = PluginHost.context(app, [impostor, genuine, twin]).home?.path
        outcome.passed = picked == "/genuine" && ambiguous == nil
        outcome.detail = "picked \(picked ?? "none"); with two of its code, \(ambiguous ?? "none")"
        return outcome
    }

    /// An app run with its repository gets the host API's FOSSIL_REPOSITORY,
    /// FOSSIL_USER, FOSSIL_CAPABILITIES and FOSSIL_URL, from that clone.
    private func fossilEnvironment(_ app: PluginHost.App, _ context: PluginHost.Context) -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "\(app.title) gets FOSSIL_REPOSITORY, FOSSIL_USER, FOSSIL_CAPABILITIES and FOSSIL_URL")
        guard let home = context.home else {
            outcome.passed = nil
            outcome.detail = "no clone of \(app.project) on this phone"
            return outcome
        }
        let env = PluginHost.environment(context, method: "GET", path: "/", query: "", body: Data(), contentType: "")
        let want = ["FOSSIL_REPOSITORY=\(home.name)", "FOSSIL_USER=\(home.login)"] + (home.url.isEmpty ? [] : ["FOSSIL_URL=\(home.url)"])
        let missing = want.filter { !env.contains($0) } + (env.contains { $0.hasPrefix("FOSSIL_CAPABILITIES=") } ? [] : ["FOSSIL_CAPABILITIES"])
        outcome.passed = missing.isEmpty
        outcome.detail = missing.isEmpty ? "\(home.name) as \(home.login)" : "missing " + missing.joined(separator: ", ")
        return outcome
    }

    /// An app page's /chat-poll wait is answered by Stone from the app's
    /// clone, in Fossil's shape: asked with name=-1, at once, with the
    /// clone's newest artifact as msgid (stone forum a12d40ff97).
    private func chatWaitAnswers(_ app: PluginHost.App, _ context: PluginHost.Context) async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "\(app.title)'s page gets an answer to its chat wait")
        guard let home = context.home else {
            outcome.passed = nil
            outcome.detail = "no clone of \(app.project) on this phone"
            return outcome
        }
        let data = await PluginSchemeHandler.chatPoll(home, after: -1)
        let msgs = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["msgs"] as? [[String: Any]] ?? []
        let msgid = msgs.last?["msgid"] as? Int ?? 0
        outcome.passed = msgid > 0
        outcome.detail = msgid > 0 ? "msgid \(msgid)" : String(decoding: data, as: UTF8.self).prefix(80).description
        return outcome
    }

    /// The `projects` reply gives each repository with a server its web
    /// address, project code and the login Stone signs with there, beside
    /// the old "names".
    private func projectsGiveAddresses(_ app: PluginHost.App, _ context: PluginHost.Context) -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "\(app.title)'s projects call gives each repository's server address and login")
        let reply = PluginHost.projects(context)
        let entries = reply["projects"] as? [[String: Any]] ?? []
        let all = (context.home.map { [$0] } ?? []) + context.others
        let served = all.filter { !$0.url.isEmpty }
        let wrong = served.filter { place in
            !entries.contains { ($0["name"] as? String) == place.name && ($0["web_url"] as? String) == place.url
                && ($0["project_code"] as? String) == place.code && ($0["login"] as? String) == place.login }
        }
        outcome.passed = (reply["names"] as? [String])?.count == all.count && entries.count == all.count && wrong.isEmpty
        outcome.detail = wrong.isEmpty ? "\(served.count) of \(all.count) with an address" : "wrong for " + wrong.map(\.name).joined(separator: ", ")
        return outcome
    }

    /// Open hand check "Syncs show the truth" (1ab5b0c9cb), made automatic:
    /// syncs each repo that has a server, as Sync All does, then checks the
    /// record its status icon shows: written by this sync, success, with
    /// the sent and received counts Fossil reported. Asked for on stone
    /// forum 212c1ae20d: routine hand steps end (maintainer, Nov 19).
    private func syncsShowTruth() async -> [VerifyOutcome] {
        var outcomes: [VerifyOutcome] = []
        for repo in store.repos where repo.remoteURL != nil {
            var outcome = VerifyOutcome(name: "\(repo.name) syncs and its icon shows success with counts")
            guard NetworkStatus.shared.online else {
                outcome.passed = nil
                outcome.detail = "offline"
                outcomes.append(outcome)
                continue
            }
            let started = Date()
            let output = try? await store.sync(repo, trigger: .verify)
            let record = store.syncRecords[repo.id]
            let fresh = record.map { $0.finishedAt >= started && $0.trigger == .verify } ?? false
            let counts = output.flatMap(RepoStore.parseArtifactCounts)
            switch record?.status {
            case .success(let sent, let received)? where fresh:
                let match = counts.map { $0.sent == sent && $0.received == received } ?? false
                outcome.passed = match
                outcome.detail = (record?.readOnly == true ? "read-only here, pulled: " : "")
                    + "sent \(sent), received \(received) in "
                    + String(format: "%.1f", Date().timeIntervalSince(started)) + " s"
                    + (match ? "" : "; Fossil's output had no matching counts line")
            case let status?:
                outcome.passed = false
                outcome.detail = fresh ? "\(status)" : "no record from this sync"
            case nil:
                outcome.passed = false
                outcome.detail = "no record from this sync"
            }
            outcomes.append(outcome)
        }
        return outcomes
    }

    // MARK: Recording

    private func record() async {
        session.recording = true
        defer { session.recording = false }
        let verdict = VerifyReport.verdict(auto: session.auto, hand: session.hand).rawValue
        let summary = VerifyReport.summary(auto: session.auto, hand: session.hand)
        let details = VerifyReport.details(auto: session.auto, hand: session.hand)
        let buildLabel = identity.label
        var done: [String] = []
        var touched: Set<UUID> = []

        // The tag: on the build's check-in, in the clone that has it.
        if let checkin = identity.fossilCheckin,
           let (repo, path, full) = await clone(containing: checkin) {
            let value = "\(verdict): Stone on the phone, build \(buildLabel): \(summary)\n\(details)"
            let result = await FossilEngine.shared.run(["tag", "add", "--user-override", ConversationStore.login(for: repo),
                                                        "audited", full, value, "-R", path])
            done.append(result.succeeded ? "Tagged \(full.prefix(10)) in \(repo.name)." : "Couldn't tag: \(result.output)")
            if result.succeeded { touched.insert(repo.id) }
        } else {
            done.append("Not tagged: no clone on this phone has this build's check-in.")
        }

        // The post: a reply to the latest post of the thread the page names.
        if let thread = list?.reportThread,
           let (repo, path, full) = await clone(containingThread: thread) {
            let id = ConversationID(repoID: repo.id, kind: .thread, key: full)
            var body = "Verify This Build, build \(buildLabel): **\(verdict)**, \(summary)."
            // Each failed automatic check by name and detail, so the post
            // alone says what failed.
            let failed = session.auto.filter { $0.passed == false }
            if !failed.isEmpty {
                body += "\n\n" + VerifyReport.details(auto: failed, hand: [])
            }
            if let latest = await ConversationStore.shared.posts(for: id, fossilPath: path)?.posts.last {
                do {
                    try await ConversationWriter.reply(in: id, to: nil, latest: latest,
                                                       login: ConversationStore.login(for: repo),
                                                       body: body, fossilPath: path)
                    done.append("Posted the summary in \(repo.name).")
                    touched.insert(repo.id)
                } catch {
                    done.append("Couldn't post: \(error.localizedDescription)")
                }
            }
        } else if list?.reportThread != nil {
            done.append("Not posted: no clone on this phone has the thread the wiki page names.")
        }

        for repo in store.repos where touched.contains(repo.id) {
            if (try? await store.sync(repo, trigger: .verify)) == nil {
                done.append("\(repo.name) didn't sync; the results will go out with its next sync.")
            }
        }
        session.resultText = done.joined(separator: "\n")
    }

    /// The clone that has check-in `prefix`, with its full hash.
    private func clone(containing prefix: String) async -> (Repo, String, String)? {
        await find("SELECT b.uuid FROM blob b JOIN event e ON e.objid = b.rid WHERE e.type = 'ci' AND b.uuid LIKE \(FossilQuery.quote(prefix + "%")) LIMIT 1")
    }

    /// The clone that has the forum thread whose first post is `prefix`.
    private func clone(containingThread prefix: String) async -> (Repo, String, String)? {
        await find(needing: "forumpost", "SELECT b.uuid FROM forumpost f JOIN blob b ON b.rid = f.froot WHERE f.fpid = f.froot AND b.uuid LIKE \(FossilQuery.quote(prefix + "%")) LIMIT 1")
    }

    /// The first clone where `sql` finds a row. With `table`, repos without
    /// that table are skipped: Fossil creates `forumpost` with a repo's first
    /// forum post, and SQLite's "no such table" on stderr would be read by a
    /// sync running at the same time as its own failure (see 1259a8b602).
    private func find(needing table: String? = nil, _ sql: String) async -> (Repo, String, String)? {
        for repo in store.repos {
            let path = store.fileURL(for: repo).path
            let rows = await Task.detached { () -> [[String]] in
                if let table, FossilQuery.columns(path, table: table).isEmpty { return [] }
                return FossilQuery.rows(path, sql)
            }.value
            if let full = rows.first?.first, !full.isEmpty { return (repo, path, full) }
        }
        return nil
    }
}

/// Loads three fixed pages through PluginSchemeHandler in an off-screen web
/// view and waits for what the page reports (VerifyView.labWorkerRuns).
/// The page starts a Worker; the worker fetches add.wasm, runs add(2, 3)
/// through WebAssembly.compile and instantiate and add(1, 4) through the
/// synchronous Module, and draws 16 random bytes ("ok 5 5 16"); the page
/// also imports lab/mod.js with import() ("import 7"). It reports both:
/// "ok 5 5 16; import 7".
@MainActor
final class LabWorkerProbe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    nonisolated static let expected = "ok 5 5 16; import 7"
    private var view: WKWebView?
    private var answer: String?

    /// A wasm module exporting add(i32, i32) -> i32 (checked with node:
    /// WebAssembly.validate is true).
    static let addWasm: [UInt8] = [
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B,
    ]

    static let page = """
        <!doctype html><meta charset="utf-8"><title>Lab worker probe</title><script>
        const say = t => window.webkit.messageHandlers.probe.postMessage(String(t));
        window.onerror = m => say("page error: " + m);
        const imported = import(new URL("lab/mod.js", location.href).href)
          .then(m => "import " + m.seven, e => "import failed: " + ((e && e.message) || e));
        try {
          const w = new Worker(new URL("lab/worker.js", location.href).href);
          w.onmessage = async e => say(e.data + "; " + await imported);
          w.onerror = async e => {
            e.preventDefault();
            say("worker error: " + (e.message || "the worker did not load") + "; " + await imported);
          };
        } catch (e) { imported.then(t => say("no Worker: " + e.message + "; " + t)); }
        </script>
        """

    /// A module script, as the Lab's Commit loads book/commit.js with a
    /// dynamic import().
    static let module = "export const seven = 3 + 4;\n"

    static let worker = """
        (async () => {
          try {
            const r = await fetch(new URL("add.wasm", self.location.href), {credentials: "same-origin"});
            if (!r.ok) throw new Error("add.wasm answered HTTP " + r.status);
            const bytes = await r.arrayBuffer();
            const m = await WebAssembly.compile(bytes);
            const a = (await WebAssembly.instantiate(m, {})).exports.add(2, 3);
            const b = new WebAssembly.Instance(new WebAssembly.Module(bytes), {}).exports.add(1, 4);
            const n = crypto.getRandomValues(new Uint8Array(16)).length;
            postMessage("ok " + a + " " + b + " " + n);
          } catch (e) { postMessage("worker failed: " + ((e && e.message) || e)); }
        })();
        """

    /// The CGI output an app would write for each path.
    static func output(_ path: String) -> WasmRunner.Result {
        var out: Data
        if path.hasSuffix("/lab/mod.js") {
            out = Data("Status: 200 OK\r\nContent-Type: text/javascript; charset=utf-8\r\n\r\n".utf8)
            out.append(Data(module.utf8))
        } else if path.hasSuffix("/lab/worker.js") {
            out = Data("Status: 200 OK\r\nContent-Type: text/javascript; charset=utf-8\r\n\r\n".utf8)
            out.append(Data(worker.utf8))
        } else if path.hasSuffix("/lab/add.wasm") {
            out = Data("Status: 200 OK\r\nContent-Type: application/wasm\r\n\r\n".utf8)
            out.append(Data(addWasm))
        } else {
            out = Data("Status: 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n".utf8)
            out.append(Data(page.utf8))
        }
        return WasmRunner.Result(code: 0, output: "", error: "", bytes: out)
    }

    /// The page's report, or why there was none within `seconds`.
    static func run(seconds: Double) async -> String {
        let probe = LabWorkerProbe()
        return await probe.load(seconds: seconds)
    }

    private func load(seconds: Double) async -> String {
        let handler = PluginSchemeHandler(module: [], context: PluginHost.Context(home: nil, others: []),
                                          runner: { _, path, _, _, _, _ in LabWorkerProbe.output(path) })
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PluginSchemeHandler.scheme)
        configuration.userContentController.add(self, name: "probe")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        view.navigationDelegate = self
        self.view = view
        // In a window, nearly invisible: iOS may suspend a web view's content
        // process when its view is in none, and the probe would then time out
        // for a reason that isn't Stone's.
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        probeWindow()?.addSubview(view)
        view.load(URLRequest(url: PluginSchemeHandler.start))
        let end = Date().addingTimeInterval(seconds)
        while answer == nil && Date() < end {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        view.stopLoading()
        view.removeFromSuperview()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "probe")
        self.view = nil
        return answer ?? "no answer in \(Int(seconds)) s"
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if answer == nil { answer = "\(message.body)" }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if answer == nil { answer = "page failed: \(error.localizedDescription)" }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if answer == nil { answer = "page failed to load: \(error.localizedDescription)" }
    }
}

/// The key window, where Verify's probes put their nearly invisible web
/// views so iOS keeps their pages running.
@MainActor
private func probeWindow() -> UIWindow? {
    UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .first(where: \.isKeyWindow)
}

/// Loads a page through PluginSchemeHandler with an app's AppChrome, as
/// PluginWebView does, and reports whether the page's window.stone.menu()
/// opened the menu (VerifyView.appMenuHook).
@MainActor
final class AppMenuProbe: NSObject, WKScriptMessageHandler {
    nonisolated static let expected = "menu opened"
    private var said: String?

    static let page = """
        <!doctype html><meta charset="utf-8"><title>Menu probe</title><script>
        try { window.stone = {menu() {}}; } catch (e) {}
        try { window.stone.menu(); }
        catch (e) { window.webkit.messageHandlers.probe.postMessage("no menu(): " + e.message); }
        </script>
        """

    static func run(seconds: Double) async -> String {
        let probe = AppMenuProbe()
        let chrome = await probe.load(page, seconds: seconds) { $0.menuShown }
        if chrome.menuShown { return expected }
        return probe.said ?? "the menu didn't open in \(Int(seconds)) s"
    }

    /// A page with viewport-fit=cover, with or without the opt-in meta:
    /// what AppChrome read, "on", "off", or why there's no answer.
    static func optIn(_ meta: Bool, seconds: Double) async -> String {
        let probe = AppMenuProbe()
        let head = "<meta name=\"viewport\" content=\"width=device-width, viewport-fit=cover\">"
            + (meta ? "<meta name=\"stone-full-screen\" content=\"on\">" : "")
        let chrome = await probe.load("<!doctype html><meta charset=\"utf-8\">\(head)<title>Opt-in probe</title><p>page",
                                      seconds: seconds) { $0.optInRead }
        if !chrome.optInRead { return "no opt-in reading in \(Int(seconds)) s" }
        return chrome.fullScreen ? "on" : "off"
    }

    /// A page with or without <meta name="stone-uv-sync" content="on">:
    /// what AppChrome read with the page's window.stone.features
    /// ("uv-sync:on;menu,uv-sync"), or why there's no answer.
    static func uvOptIn(_ meta: Bool, seconds: Double) async -> String {
        let probe = AppMenuProbe()
        let head = meta ? "<meta name=\"stone-uv-sync\" content=\"on\">" : ""
        let chrome = await probe.load("<!doctype html><meta charset=\"utf-8\">\(head)<title>uv-sync probe</title><p>page",
                                      seconds: seconds) { $0.uvRead != nil }
        return chrome.uvRead ?? "no uv-sync reading in \(Int(seconds)) s"
    }

    static func browserStorage() async -> VerifyOutcome {
        var outcome = VerifyOutcome(name: "App pages share local storage only within the same store")
        let sharedID = UUID()
        let first = "verify-\(UUID())"
        let second = "verify-\(UUID())"
        var failures = [String]()

        func pair(_ label: String, store: WKWebsiteDataStore?) async {
            func page(_ script: String, app: String) async -> String {
                let probe = AppMenuProbe()
                let html = """
                    <!doctype html><script>
                    const report = value => window.webkit.messageHandlers.probe.postMessage(value);
                    try { \(script) } catch (e) { report("error: " + e.message); }
                    </script>
                    """
                _ = await probe.load(html, seconds: 15, app: app, store: store) { _ in false }
                return probe.said ?? "no answer in 15 s"
            }

            let value = UUID().uuidString
            let write = "localStorage.setItem('stone-verify', '\(value)'); report('written');"
            let written = await page(write, app: first)
            guard written == "written" else {
                failures.append("\(label) write: \(written)")
                return
            }
            let result = await page("report(JSON.stringify(localStorage.getItem('stone-verify')));", app: second)
            let expected = store == nil ? "null" : "\"\(value)\""
            if result != expected { failures.append("\(label) read: expected \(expected), got \(result)") }
        }

        await pair("Same store", store: WKWebsiteDataStore(forIdentifier: sharedID))
        await pair("Different apps", store: nil)
        for id in Set([sharedID, PluginSchemeHandler.storeID(for: first), PluginSchemeHandler.storeID(for: second)]) {
            do { try await WKWebsiteDataStore.remove(forIdentifier: id) }
            catch { failures.append("Removing store \(id): \(error.localizedDescription)") }
        }
        outcome.passed = failures.isEmpty
        outcome.detail = failures.isEmpty ? "Same store read the value. Different app read null." : failures.joined(separator: "\n")
        return outcome
    }

    private func load(_ html: String, seconds: Double, app: String? = nil, store: WKWebsiteDataStore? = nil,
                      until done: (AppChrome) -> Bool) async -> AppChrome {
        let chrome = AppChrome()
        let handler = PluginSchemeHandler(module: [], context: PluginHost.Context(home: nil, others: [], app: app ?? ""),
                                          runner: { _, _, _, _, _, _ in AppMenuProbe.output(html) })
        let configuration = WKWebViewConfiguration()
        if let store {
            configuration.websiteDataStore = store
        } else if app != nil {
            handler.configureStorage(on: configuration)
            // Never let a regression write Verify’s marker to the default store.
            guard configuration.websiteDataStore.identifier != nil, configuration.websiteDataStore !== WKWebsiteDataStore.default() else {
                said = "missing app store identifier"
                return chrome
            }
        }
        configuration.setURLSchemeHandler(handler, forURLScheme: PluginSchemeHandler.scheme)
        chrome.install(on: configuration)
        configuration.userContentController.add(self, name: "probe")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        chrome.attach(to: view)
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        probeWindow()?.addSubview(view)
        view.load(URLRequest(url: PluginSchemeHandler.start))
        let end = Date().addingTimeInterval(seconds)
        while !done(chrome) && said == nil && Date() < end {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        view.stopLoading()
        view.removeFromSuperview()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "probe")
        view.configuration.userContentController.removeScriptMessageHandler(forName: AppChrome.messageName)
        return chrome
    }

    static func output(_ html: String) -> WasmRunner.Result {
        var out = Data("Status: 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n".utf8)
        out.append(Data(html.utf8))
        return WasmRunner.Result(code: 0, output: "", error: "", bytes: out)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if said == nil { said = "\(message.body)" }
    }
}
