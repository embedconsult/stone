import BackgroundTasks
import SwiftUI
import UIKit

/// App entry point. Owns the single `RepoStore` and presents the repo list.
@main
struct StoneApp: App {
    // `.shared`, not a fresh instance: BackgroundSyncScheduler's BGTask
    // handlers (registered below, in init(), before this or any other
    // SwiftUI state exists) need to reach the exact same repo list this
    // view hierarchy shows -- see RepoStore.shared's doc.
    @StateObject private var store = RepoStore.shared
    @AppStorage("commitAuthor") private var commitAuthor = "stone"
    @Environment(\.scenePhase) private var scenePhase

    /// Owns the navigation path so a tapped notification (DeepLinkRouter)
    /// can push straight to a repo from outside the view that normally
    /// drives navigation (RepoListView's row taps) -- ticket 1a55c5d8b8.
    @State private var path = NavigationPath()
    @ObservedObject private var deepLinkRouter = DeepLinkRouter.shared
    @ObservedObject private var openApp = OpenApp.shared
    @Environment(\.openURL) private var openURL

    init() {
        AppScreenLog.reportPreviousExit()
        // Fossil's user, trust store and home, before anything can sync:
        // a background task can launch Stone with no screen, so setting
        // them when the first screen appeared left those syncs without a
        // CA bundle ("Unable to verify SSL cert", stone forum 03cd8771ae).
        // scripts/test-launch-setup.sh checks this stays here.
        FossilEngine.configureProcess(user: UserDefaults.standard.string(forKey: "commitAuthor") ?? "stone")
        // Must happen before the app finishes launching -- BGTaskScheduler
        // throws at submit-time otherwise. `init()` runs before any scene
        // is presented, which is early enough.
        BackgroundSyncScheduler.register()
        // Forces NotificationManager's lazy singleton to exist now (not on
        // first use later), so its UNUserNotificationCenterDelegate is
        // already wired before the OS could ever deliver a
        // didReceiveResponse callback -- including a cold launch triggered
        // by tapping a notification.
        _ = NotificationManager.shared
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $path) {
                RepoListView()
            }
            .environmentObject(store)
            // The open app's screen hangs here, at the root, so nothing the
            // screens below redraw can take it away (OpenApp).
            .fullScreenCover(item: $openApp.app) { app in
                PluginView(app: app)
                    .environmentObject(store)
            }
            // An overlay, not a ZStack sibling: it can never change the
            // layout underneath, so the keyboard still lifts the reply box.
            .overlay { BuildIdentityOverlay() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                PluginHost.queue.async {
                    stone_wasm_drop_loaded()
                    HangLog.doing("Memory warning: dropped the kept app module")
                }
            }
            .onChange(of: deepLinkRouter.pending) { _, destination in
                guard let destination,
                      let repo = store.repos.first(where: { $0.id == destination.repoID })
                else { return }
                path.append(repo)
            }
            .onChange(of: deepLinkRouter.pendingConversation) { _, id in
                guard let id else { return }
                path.append(AppRoute.conversation(id))
                deepLinkRouter.clearConversation()
            }
            .onChange(of: deepLinkRouter.requestsScreenRequested) { _, requested in
                guard requested else { return }
                path.append(AppRoute.requests)
                deepLinkRouter.clearRequestsScreenRequest()
            }
            // TicketOpener (ticket 98c06fb7a7): the ticket isn't in any
            // local clone even after a fresh sync -- open the server's own
            // page externally rather than ever landing on an empty local
            // ticket page.
            .onChange(of: deepLinkRouter.pendingRemoteURL) { _, url in
                guard let url else { return }
                openURL(url)
                deepLinkRouter.clearRemote()
            }
        }
        // Submitted here rather than only from inside a running background
        // task, so there is always a next attempt pending even the very
        // first time the app backgrounds -- a task that never once ran
        // can't reschedule itself.
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                AppScreenLog.setForeground(true)
                HangLog.shared.setWatching(true)
                ForegroundSync.shared.start(store: store)
            case .background:
                AppScreenLog.setForeground(false)
                HangLog.shared.setWatching(false)
                ForegroundSync.shared.stop()
                BackgroundSyncScheduler.scheduleAll()
            default:
                break
            }
        }
    }
}
