import Foundation

/// A record of each time Stone stopped answering: the main thread didn't
/// run a small task within half a second. Each entry says when it started, what
/// Stone had been doing just before (sync phases, conversation scans,
/// reloads, sends), and, when it ends, how long it lasted.
///
/// Why: the maintainer reported the app hanging, and the sync log can't
/// show it, because that log is written when a sync finishes, not while the
/// app hangs (stone forum aff1da83ce and 58ad319939, Nov 20). The watchdog
/// runs on its own thread and appends to a file the moment a hang passes
/// half a second, so the entry is there even if the app is closed while hung.
///
/// It only watches while Stone is in front: a suspended app also stops
/// answering, and that isn't a hang.
final class HangLog: @unchecked Sendable {
    static let shared = HangLog()

    static let threshold: TimeInterval = 0.5
    private static let recentCount = 8
    private static let keptLines = 400

    private let lock = NSLock()
    /// Entries come from the watchdog's thread and from `fault`.
    private let fileLock = NSLock()
    private var recent: [String] = []
    private var appFaults: [String: Date] = [:]
    private var appFaultCount = 0
    private var watching = false
    /// Changes each time Stone comes to the front, so a check that spanned
    /// a suspension is never counted as a hang.
    private var generation = 0
    private var thread: Thread?

    private let fileURL: URL? = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("hang-log.txt")

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm:ss a"
        return f
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d h:mm:ss a"
        return f
    }()

    /// Notes what Stone is doing now. A hang's entry lists the last few.
    static func doing(_ what: String) {
        shared.note(what)
    }

    private func note(_ what: String) {
        let line = "\(Self.clock.string(from: Date())) \(what)"
        lock.lock(); defer { lock.unlock() }
        recent.append(line)
        if recent.count > Self.recentCount { recent.removeFirst(recent.count - Self.recentCount) }
    }

    /// Writes an entry now for a fault that isn't a freeze, such as a sync
    /// the bridge ended because no data came (forum bf03cfb54e: stuck syncs
    /// left no entry, since the screen kept answering). Written whether or
    /// not Stone is in front.
    static func fault(_ what: String) {
        let recent = shared.current().recent
        shared.append("\(stamp.string(from: Date())): \(what) Just before: "
                      + (recent.isEmpty ? "nothing noted" : recent.joined(separator: "; ")))
    }

    /// An app's failure (a failed import, a page that answered 500), kept
    /// so the cause isn't lost behind a bare status (forum b8f7b45dab). An
    /// app can fail in a loop, so the same key is written at most once a
    /// minute and at most 30 app entries a launch, leaving room for hangs.
    static func appFault(_ key: String, _ what: String) {
        let now = Date()
        shared.lock.lock()
        let last = shared.appFaults[key]
        let fresh = last == nil || now.timeIntervalSince(last!) >= 60
        let room = shared.appFaultCount < 30
        if fresh && room {
            shared.appFaults[key] = now
            shared.appFaultCount += 1
        }
        let count = shared.appFaultCount
        shared.lock.unlock()
        guard fresh && room else { return }
        fault(count == 30 ? "\(what) (Stone logs no more app failures until it restarts.)" : what)
    }
    /// Stone came to the front (true) or left it (false).
    func setWatching(_ on: Bool) {
        lock.lock()
        watching = on
        if on { generation += 1 }
        let needsThread = on && thread == nil
        lock.unlock()
        if needsThread { startThread() }
        note(on ? "came to the front" : "left the front")
    }

    /// The whole log, oldest first.
    func text() -> String {
        guard let fileURL, let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return "" }
        return text
    }

    private func startThread() {
        trim()
        let t = Thread { [weak self] in self?.run() }
        t.name = "HangLog"
        t.qualityOfService = .userInitiated
        lock.lock(); thread = t; lock.unlock()
        t.start()
    }

    private func current() -> (watching: Bool, generation: Int, recent: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (watching, generation, recent)
    }

    private func run() {
        while true {
            let before = current()
            guard before.watching else {
                Thread.sleep(forTimeInterval: 0.5)
                continue
            }
            let answered = DispatchSemaphore(value: 0)
            let sent = Date()
            DispatchQueue.main.async { answered.signal() }
            if answered.wait(timeout: .now() + Self.threshold) == .success {
                // A short rest, so a freeze that starts between checks is
                // still caught: one of 0.6 s or more always is; one between
                // 0.5 and 0.6 s may not be.
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            let now = current()
            guard now.watching, now.generation == before.generation else {
                answered.wait()
                continue
            }
            append("\(Self.stamp.string(from: sent)): Stone stopped answering. Just before: "
                   + (now.recent.isEmpty ? "nothing noted" : now.recent.joined(separator: "; ")))
            answered.wait()
            let seconds = Date().timeIntervalSince(sent)
            append("\(Self.stamp.string(from: Date())): answering again after "
                   + String(format: "%.1f", seconds) + " s"
                   + (current().generation == before.generation ? "" : " (it had left the front meanwhile)"))
        }
    }

    private func append(_ line: String) {
        guard let fileURL, let data = (line + "\n").data(using: .utf8) else { return }
        fileLock.lock(); defer { fileLock.unlock() }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Keeps the newest lines only, so the file can't grow without bound.
    private func trim() {
        let lines = text().split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > Self.keptLines, let fileURL else { return }
        let kept = lines.suffix(Self.keptLines).joined(separator: "\n")
        try? kept.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}

/// Remembers the open screen in memory while Stone is in the background.
/// Only a screen open in the foreground leaves a marker for the next launch.
enum AppScreenLog {
    private static let key = "foregroundAppScreen"
    @MainActor private static var openScreen: [String: Any]?
    @MainActor private static var inForeground = false

    @MainActor static func opened(_ name: String) {
        openScreen = ["name": name, "openedAt": Date()]
        updateMarker()
    }

    @MainActor static func closed() {
        openScreen = nil
        updateMarker()
    }

    @MainActor static func setForeground(_ foreground: Bool) {
        inForeground = foreground
        updateMarker()
    }

    @MainActor private static func updateMarker() {
        if inForeground, let openScreen {
            UserDefaults.standard.set(openScreen, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static func reportPreviousExit() {
        let defaults = UserDefaults.standard
        if let fault = previousExitFault(defaults.dictionary(forKey: key)) {
            HangLog.fault(fault)
        }
        defaults.removeObject(forKey: key)
    }

    static func previousExitFault(_ marker: [String: Any]?) -> String? {
        guard let name = marker?["name"] as? String, !name.isEmpty,
              let openedAt = marker?["openedAt"] as? Date else { return nil }
        return "Stone ended while \(name) was open and Stone was in front (opened at \(openedAt.formatted(date: .abbreviated, time: .standard))). "
            + "If Stone quit by itself, iOS keeps a report under Settings > Privacy & Security > Analytics & Improvements > Analytics Data."
    }
}
