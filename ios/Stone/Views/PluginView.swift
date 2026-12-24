import CryptoKit
import SwiftUI
import WebKit

/// A bundled app as a page: every request the page makes, forms included,
/// runs the module once through PluginHost, and its CGI response is what
/// the web view shows.
struct PluginView: View {
    let app: PluginHost.App
    @EnvironmentObject private var store: RepoStore
    @State private var handler: PluginSchemeHandler?
    @State private var problem: String?
    /// The repository this view told ChatCache about, to tell it again on
    /// closing.
    @State private var watching: UUID?
    /// The app's menu (AppChrome): opened by the page's window.stone.menu()
    /// or a swipe in from the right edge.
    @StateObject private var chrome = AppChrome()
    /// Close the app once its menu has gone away.
    @State private var closing = false
    @State private var closeTapped = false
    @State private var openedAt = ContinuousClock().now
    @Environment(\.dismiss) private var dismiss

    // An app that opts in with <meta name="stone-full-screen" content="yes">
    // has the whole screen (Jason, ocx-console ce5ff357ec, option 1 of stone
    // 0342263111): no bars of Stone's, and the page draws under the status
    // bar and home indicator. Any other app keeps a top bar (Apps, its name,
    // its menu) and Now Playing, inside the safe areas: a page that set
    // viewport-fit=cover without padding for them put its controls where
    // no finger reaches (Jason, ocx-console 4c6d575fee: "I cannot open the
    // discussion list"). The keyboard's area is kept clear either way.
    var body: some View {
        Group {
            if let handler {
                PluginWebView(handler: handler, chrome: chrome)
                    .ignoresSafeArea(chrome.fullScreen ? SafeAreaRegions.container : [])
                    .overlay { WaitingNotice(handler: handler, title: app.title) }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if !chrome.fullScreen {
                            AppBar(title: app.title, menu: { chrome.menuShown = true }, close: { close() })
                        }
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if !chrome.fullScreen { NowPlayingBar() }
                    }
            } else if let problem {
                ContentUnavailableView {
                    Label("The app didn't load", systemImage: "puzzlepiece")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Close") { close() }
                }
            } else {
                ProgressView()
                    .overlay(alignment: .topTrailing) {
                        Button("Close") { close() }.padding()
                    }
            }
        }
        .sheet(isPresented: $chrome.menuShown, onDismiss: {
            if closing { close() }
        }) {
            AppMenu(title: app.title,
                    reload: { chrome.menuShown = false; chrome.webView?.reload() },
                    close: {
                        closeTapped = true
                        closing = true
                        chrome.menuShown = false
                    })
        }
        // An app's forum_post is recorded on the phone; sync sends it, and
        // the repository's sync status shows any refusal (ocx_host_v1).
        // The page asked for its repository's unversioned files: kept for
        // that repository, which syncs now (RepoStore.setUVSync).
        .onChange(of: chrome.uvSync) { _, asked in
            guard asked, let home = PluginHost.context(app, store).home,
                  let repo = store.repos.first(where: { store.fileURL(for: $0).path == home.path }) else { return }
            store.setUVSync(repo.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: HostV1.wrote)) { note in
            guard let path = note.object as? String,
                  let repo = store.repos.first(where: { store.fileURL(for: $0).path == path }) else { return }
            store.syncAfterAppPost(repo)
        }
        .onAppear {
            closeTapped = false
            openedAt = ContinuousClock().now
            AppScreenLog.opened(app.name)
        }
        .task {
            HangLog.doing("open \(app.name)")
            let clock = ContinuousClock()
            let start = clock.now
            let module = PluginHost.module(app)
            let elapsed = start.duration(to: clock.now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            if let module {
                HangLog.doing("\(app.name) module checked in \(milliseconds) ms")
                handler = PluginSchemeHandler(module: module, context: PluginHost.context(app, store))
            } else {
                HangLog.doing("\(app.name) module failed its check in \(milliseconds) ms")
                problem = "\(app.name)'s module doesn't match its release.txt."
            }
        }
        // While the app is open its repository's chat is followed and its
        // lines kept, for chat_read (ChatCache).
        .task {
            guard let home = PluginHost.context(app, store).home,
                  let repo = store.repos.first(where: { store.fileURL(for: $0).path == home.path }),
                  repo.remoteURL != nil else { return }
            watching = repo.id
            await ChatCache.shared.appOpened(repo, code: home.code)
        }
        .onDisappear {
            AppScreenLog.closed()
            if closeTapped {
                HangLog.doing("\(app.name) closed by Close")
            } else {
                let elapsed = openedAt.duration(to: ContinuousClock().now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let time = String(format: "%.3f", seconds)
                let moduleState: String
                if handler != nil {
                    moduleState = "module loaded"
                } else if problem != nil {
                    moduleState = "module failed"
                } else {
                    moduleState = "module still loading"
                }
                HangLog.fault("\(app.name)'s screen closed without a Close tap, \(time) s after it opened, \(moduleState).")
            }
            if let watching { ChatCache.shared.appClosed(watching) }
            watching = nil
        }
    }

    @MainActor private func close() {
        closeTapped = true
        dismiss()
    }
}

/// Stone's apps, opened from the home screen's four squares: each bundled
/// app with the project and check-in it was built from, whether that
/// project's repository is on this phone, and its switch. An app is off
/// until switched on, and only an app that's on opens.
struct AppsView: View {
    @EnvironmentObject private var store: RepoStore
    @State private var projectCounts: [String: Int]?

    var body: some View {
        List {
            if PluginHost.apps.isEmpty {
                Text("No apps in this build.")
            }
            ForEach(PluginHost.apps) { app in
                AppRow(app: app, repoHere: projectCounts.map { $0[app.projectCode] == 1 })
            }
        }
        .navigationTitle("Apps")
        .task(id: store.repos) {
            projectCounts = nil
            let paths = store.repos.map { store.fileURL(for: $0).path }
            // Match context's single-clone rule without reading files in each row.
            let counts = await Task.detached {
                var counts: [String: Int] = [:]
                for path in paths {
                    let code = PluginHost.projectCode(path)
                    if !code.isEmpty { counts[code, default: 0] += 1 }
                }
                return counts
            }.value
            guard !Task.isCancelled else { return }
            projectCounts = counts
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { HangLog.doing("Apps list shown") }
        .onDisappear { HangLog.doing("Apps list left") }
    }
}

private struct AppRow: View {
    let app: PluginHost.App
    let repoHere: Bool?
    @AppStorage private var on: Bool

    init(app: PluginHost.App, repoHere: Bool?) {
        self.app = app
        self.repoHere = repoHere
        _on = AppStorage(wrappedValue: false, PluginHost.switchKey(app))
    }

    var body: some View {
        Section {
            Toggle(isOn: $on) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.title).font(.headline)
                    Text("\(app.project), check-in \(String(app.checkin.prefix(10)))")
                        .font(.caption).foregroundStyle(.secondary)
                    if let repoHere {
                        Text(repoHere ? "Its repository is on this phone" : "Its repository isn't on this phone")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Checking repositories…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if on {
                Button {
                    OpenApp.shared.app = app
                } label: {
                    Label("Open \(app.title)", systemImage: "puzzlepiece")
                }
            }
        }
    }
}

/// The app on screen, presented from the window's root (StoneApp), never
/// from its row in the Apps list. A cover hung from a List row inside a
/// pushed screen went away whenever a store change redrew that list, and an
/// app's first open makes such changes (its sync, its repository's
/// unversioned files switched on, its chat feed): Jason's apps closed back
/// to the Apps list on the first open and stayed open on the second
/// (ocx-console 700231591a, stone 1c00d72cb5).
final class OpenApp: ObservableObject {
    static let shared = OpenApp()
    @Published var app: PluginHost.App?
}

/// The app's menu, from window.stone.menu() or the right-edge swipe. It
/// names the app, not Stone: a user of a distributed app needn't know what
/// Stone or OCX are (Jason, ocx-console ce5ff357ec).
/// The bar above an app that hasn't opted in to the whole screen: back to
/// Stone's Apps, the app's name, and its menu (Reload, Close, Now Playing).
private struct AppBar: View {
    let title: String
    let menu: () -> Void
    let close: () -> Void

    var body: some View {
        HStack {
            Button(action: close) {
                Label("Apps", systemImage: "chevron.left")
            }
            Spacer()
            Text(title).font(.headline).lineLimit(1)
            Spacer()
            Button(action: menu) {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("\(title) menu")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct AppMenu: View {
    let title: String
    let reload: () -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                NowPlayingBar()
                List {
                    Button(action: reload) {
                        Label("Reload \(title)", systemImage: "arrow.clockwise")
                    }
                    Button(action: close) {
                        Label("Close \(title)", systemImage: "xmark.circle")
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}

/// What lets an app have the whole screen and still be left: the page's
/// window.stone.menu() and a swipe in from the right edge both open
/// AppMenu. The page labels its own entry however it likes; Stone shows
/// it nothing. The right edge, because neither Baseball Beagle nor the
/// Console uses it, and iOS keeps the left (back) and bottom (Home) edges.
@MainActor
final class AppChrome: NSObject, ObservableObject, WKScriptMessageHandler, UIGestureRecognizerDelegate {
    @Published var menuShown = false
    /// The page opted in to the whole screen with
    /// <meta name="stone-full-screen" content="yes"> (read at document end).
    @Published var fullScreen = false
    /// The opt-in has been read for the current page (Verify's check).
    var optInRead = false
    /// The page asked for its repository's unversioned files with
    /// <meta name="stone-uv-sync" content="on"> (read at document end).
    @Published var uvSync = false
    /// That has been read, with window.stone.features as the page saw it
    /// (Verify's check); nil until then.
    var uvRead: String?
    weak var webView: WKWebView?

    static let messageName = "stoneMenu"
    /// What this Stone offers a page, in window.stone.features: "menu"
    /// (window.stone.menu()) and "uv-sync" (it honors
    /// <meta name="stone-uv-sync" content="on">), so a page can tell an
    /// older Stone that would keep shared files on the phone.
    static let features = ["menu", "uv-sync"]

    /// window.stone.menu() and window.stone.features, fixed before the
    /// page's own scripts run.
    static let hook = WKUserScript(source: """
        (() => {
          const menu = () => { window.webkit.messageHandlers.\(messageName).postMessage(""); };
          const features = Object.freeze([\(features.map { "\"\($0)\"" }.joined(separator: ", "))]);
          Object.defineProperty(window, "stone", {value: Object.freeze({menu, features}), writable: false, configurable: false});
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true)

    /// The page's opt-in to the whole screen, read once its document is
    /// parsed: exactly <meta name="stone-full-screen" content="on"> (agreed
    /// with Console Dev and Baseball Beagle). Its reply is told from menu()'s
    /// by its text.
    /// The same for unversioned sync: exactly
    /// <meta name="stone-uv-sync" content="on">, with the features the page
    /// sees ("uv-sync:on;menu,uv-sync").
    static let optIn = WKUserScript(source: """
        window.webkit.messageHandlers.\(messageName).postMessage(
          document.querySelector('meta[name="stone-full-screen"][content="on"]') ? "full-screen:on" : "full-screen:off");
        window.webkit.messageHandlers.\(messageName).postMessage(
          (document.querySelector('meta[name="stone-uv-sync"][content="on"]') ? "uv-sync:on;" : "uv-sync:off;")
          + ((window.stone && window.stone.features) || []).join(","));
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)

    /// Gives a configuration the hook and the opt-in check, answered by
    /// this chrome.
    func install(on configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(Self.hook)
        configuration.userContentController.addUserScript(Self.optIn)
        configuration.userContentController.add(self, name: Self.messageName)
    }

    /// The right-edge swipe, on the app's web view.
    func attach(to view: WKWebView) {
        webView = view
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgeSwiped(_:)))
        edge.edges = .right
        edge.delegate = self
        view.addGestureRecognizer(edge)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? String, body.hasPrefix("full-screen:") {
            fullScreen = body == "full-screen:on"
            optInRead = true
        } else if let body = message.body as? String, body.hasPrefix("uv-sync:") {
            uvSync = body.hasPrefix("uv-sync:on;")
            uvRead = body
        } else {
            menuShown = true
        }
    }

    @objc func edgeSwiped(_ gesture: UIScreenEdgePanGestureRecognizer) {
        if gesture.state == .began { menuShown = true }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Answers the page's requests (scheme stone-plugin) by running the module.
/// Each app has its own website data store for browser storage.
final class PluginSchemeHandler: NSObject, WKURLSchemeHandler, ObservableObject {
    static let scheme = "stone-plugin"

    /// Runs of the module not yet answered (not counting /chat-poll waits,
    /// which wait by design), so the page can say it's waiting instead of
    /// staying blank (forum a77ce66d36).
    @Published private(set) var running = 0
    /// Whether any run has answered yet, i.e. the page has drawn something.
    @Published private(set) var answered = false
    static let start = URL(string: "\(scheme)://plugin/")!

    private let module: [UInt8]
    private let context: PluginHost.Context
    private var stopped = Set<ObjectIdentifier>()
    /// Answers a request in place of the app's module: (method, path,
    /// query, body, content type, own page) to the module's CGI output.
    /// Only Verify's checks set it (LabWorkerProbe), so a real web view
    /// can load fixed pages through this handler's own response path.
    typealias Runner = @MainActor (String, String, String, Data, String, Bool) async -> WasmRunner.Result
    private let runner: Runner?

    init(module: [UInt8], context: PluginHost.Context, runner: Runner? = nil) {
        self.module = module
        self.context = context
        self.runner = runner
    }

    static func storeID(for app: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(("stone-app-store:" + app).utf8)).prefix(16))
        b[6] = (b[6] & 0x0f) | 0x50
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    @MainActor
    func configureStorage(on configuration: WKWebViewConfiguration) {
        // What apps stored in the shared default store stays there, unread by any app.
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.storeID(for: context.app))
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let request = task.request
        let url = request.url ?? Self.start
        let method = request.httpMethod ?? "GET"
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let type = request.value(forHTTPHeaderField: "Content-Type") ?? ""
        // A page's own fetch, not a page being opened: a failed run answers
        // it with JSON {"error": why}, which a page script can show.
        // A write needs a POST sent by the app's own page: its document and,
        // when WebKit gives one, its Origin are stone-plugin:// (the view
        // also never leaves that scheme; PluginWebView). The scheme alone names
        // the app: each open app gets its own handler bound to its module and
        // context (PluginView.swift:100), registered in a configuration of its
        // own (makeUIView), so no stone-plugin request reaches another app.
        let origin = request.value(forHTTPHeaderField: "Origin")
        let ownPage = request.mainDocumentURL?.scheme == Self.scheme
            && (origin == nil || origin!.hasPrefix("\(Self.scheme)://"))
        let fetched = request.mainDocumentURL != url
            && !(request.value(forHTTPHeaderField: "Accept") ?? "").contains("text/html")
        let id = ObjectIdentifier(task)
        if method == "GET", url.path.hasSuffix("/chat-poll") {
            let label = url.path.dropLast("/chat-poll".count).split(separator: "/").last.map(String.init)
            let place: PluginHost.Place? = label == nil ? context.home : context.place(label)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = items.first(where: { $0.name == "name" })?.value.flatMap { Int($0) } ?? -1
            Task { @MainActor in
                let page = await Self.chatPoll(place, after: after)
                guard !stopped.contains(id) else { return }
                let response = HTTPURLResponse(url: url, statusCode: place == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json", "Content-Length": String(page.count)])!
                task.didReceive(response)
                task.didReceive(page)
                task.didFinish()
            }
            return
        }
        Task { @MainActor in
            running += 1
            defer { running -= 1 }
            let result: WasmRunner.Result
            if let runner {
                result = await runner(method, url.path, url.query ?? "", body, type, ownPage)
            } else {
                result = await PluginHost.run(module, context, method: method, path: url.path, query: url.query ?? "",
                                              body: body, contentType: type, ownPage: ownPage)
            }
            let times = result.times
            HangLog.doing("\(context.app) \(method) \(url.path): \(Int(result.queueMS)) ms in line, "
                          + "Fossil read \(Int(result.fossilMS)) ms, Wasm lock \(Int(times.lock_ms)) ms, loaded in \(Int(times.load_ms)) ms, "
                          + "created instance in \(Int(times.instantiate_ms)) ms, ran in \(Int(times.main_ms)) ms")
            guard !stopped.contains(id) else { return }
            let (status, headers, page) = Self.response(result, json: fetched, request: "\(method) \(url.path)")
            if status >= 500 {
                // The page may show only the status; the Hang Log keeps why.
                let failed = result.code != 0 || result.bytes.isEmpty
                let text = failed
                    ? Self.failure(result, request: "\(method) \(url.path)")
                    : "An app's page \(method) \(url.path) answered \(status): " + String(decoding: page.prefix(300), as: UTF8.self)
                let line = text.prefix(600).split(separator: "\n").prefix(4).joined(separator: " ")
                HangLog.appFault("page \(url.path) \(status)", line)
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            task.didReceive(response)
            task.didReceive(page)
            task.didFinish()
            answered = true
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    /// The page's /chat-poll (or /PROJECT/chat-poll) wait, answered by
    /// Stone in Fossil's reply shape, since the page waits on it as on the
    /// server (stone forum a12d40ff97). Fossil doesn't sync chat to clones,
    /// so on the phone the event is the clone changing: msgid is the
    /// clone's newest artifact (max rid). With name < 0 it answers at once;
    /// otherwise when a sync leaves a newer artifact, waking on each
    /// finished sync (never a timer), or with no messages after 60 s.
    static func chatPoll(_ place: PluginHost.Place?, after: Int) async -> Data {
        guard let place else { return Data("{\"msgs\":[]}".utf8) }
        let deadline = Date().addingTimeInterval(60)
        while true {
            let newest = Int(FossilQuery.rows(place.path, "SELECT max(rid) FROM blob").first?.first ?? "") ?? 0
            if after < 0 || newest > after {
                let msg = "{\"msgid\":\(newest),\"xfrom\":\"stone\",\"xmsg\":\"\(place.name) changed\"}"
                return Data("{\"msgs\":[\(msg)]}".utf8)
            }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return Data("{\"msgs\":[]}".utf8) }
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in NotificationCenter.default.notifications(named: RepoStore.syncFinished) { return }
                }
                group.addTask { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
                await group.next()
                group.cancelAll()
            }
        }
    }
    /// Why a run gave no page, in words: the module's error, what it was
    /// answering, and what a wasm "unreachable" trap means.
    static func failure(_ result: WasmRunner.Result, request: String) -> String {
        var why = "The app stopped" + (request.isEmpty ? "" : " while answering \(request)") + ": "
            + (result.error.isEmpty ? "exit \(result.code), no page" : result.error.trimmingCharacters(in: .whitespacesAndNewlines))
        if result.code != 0, result.error.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("unreachable") {
            why += " (the module ended itself; in a Crystal app, an error it raised, which WebAssembly can't catch)"
        }
        return why
    }
    private static func read(_ stream: InputStream) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        stream.open()
        defer { stream.close() }
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    /// The CGI response split into status, headers and page; a failed run
    /// becomes a page saying why, or, for a page's own fetch (`json`),
    /// {"error": why}: the Console shows a fetch's "error", and an HTML page
    /// it can't parse left only "Couldn't post the message." (ocx-console
    /// forum 8cde6f1077).
    static func response(_ result: WasmRunner.Result, json: Bool = false, request: String = "") -> (Int, [String: String], Data) {
        let output = result.bytes
        guard result.code == 0, !output.isEmpty else {
            let why = failure(result, request: request)
            if json {
                let data = (try? JSONSerialization.data(withJSONObject: ["error": why])) ?? Data("{}".utf8)
                return (500, ["Content-Type": "application/json"], data)
            }
            let page = "<!doctype html><meta name=\"viewport\" content=\"width=device-width\"><h3>The plugin failed</h3><pre>"
                + why.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") + "</pre>"
            return (500, ["Content-Type": "text/html; charset=utf-8"], Data(page.utf8))
        }
        var status = 200
        var headers: [String: String] = [:]
        // Split as bytes, not text: the page may be binary (the Lab's
        // compiler.wasm, images, fonts), and as a String it was cut at its
        // first zero byte and its other bytes changed (stone run 92e392368a).
        var head = ""
        var page = output
        for separator in ["\r\n\r\n", "\n\n"] {
            if let range = output.range(of: Data(separator.utf8)) {
                head = String(decoding: output[..<range.lowerBound], as: UTF8.self)
                page = Data(output[range.upperBound...])
                break
            }
        }
        for line in head.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key.lowercased() == "status" {
                status = Int(value.prefix(3)) ?? 200
            } else if key.lowercased() != "content-length" {
                headers[key] = value
            }
        }
        headers["Content-Length"] = String(page.count)
        return (status, headers, page)
    }
}

/// Shown over an app's page while its first run hasn't answered for 2 s:
/// what it waits on, instead of a blank page. Later runs (forms, fetches)
/// show nothing, so a drawn page is never covered (forum a77ce66d36: the
/// Console and Hello were black while a stuck sync held Fossil, which the
/// Console's fossil() calls wait for, and Hello's run queued behind the
/// Console's on PluginHost.queue).
private struct WaitingNotice: View {
    @ObservedObject var handler: PluginSchemeHandler
    @EnvironmentObject private var store: RepoStore
    let title: String
    @State private var shown = false

    var body: some View {
        Group {
            if shown && waiting {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Waiting for \(title) to answer").font(.headline)
                    Text(reason).font(.caption).multilineTextAlignment(.center)
                }
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding()
            }
        }
        .task(id: waiting) {
            shown = false
            guard waiting else { return }
            try? await Task.sleep(for: .seconds(2))
            shown = !Task.isCancelled
        }
    }

    private var waiting: Bool { handler.running > 0 && !handler.answered }

    private var reason: String {
        let busy = store.repos.filter { store.syncingRepos.contains($0.id) }.map(\.name)
        if busy.isEmpty { return "Its run hasn't finished, and nothing is syncing." }
        return "Syncing " + busy.joined(separator: ", ")
            + ". Apps that call Fossil wait for it, and other apps' pages wait behind them. A sync that gets no data ends after 60 s."
    }
}

private struct PluginWebView: UIViewRepresentable {
    let handler: PluginSchemeHandler
    let chrome: AppChrome

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PluginSchemeHandler.scheme)
        handler.configureStorage(on: configuration)
        chrome.install(on: configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)
        chrome.attach(to: view)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: PluginSchemeHandler.start))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    func makeCoordinator() -> Keeper { Keeper() }

    /// Keeps the app's view on the app's own pages: any other address opens
    /// in the browser, so no other site's page runs where it could send the
    /// app a POST (ocx_host_v1 writes).
    @MainActor
    final class Keeper: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if url.scheme == PluginSchemeHandler.scheme || url.absoluteString == "about:blank" { return .allow }
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? "") {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            return .cancel
        }
    }
}
