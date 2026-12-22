import Foundation
import Combine

/// Watches the hook's state files and publishes one traffic light per live Claude Code session.
///
/// The status comes from `~/.claude/notch/notch-hook.py`. On top of that, a request that is
/// waiting in the notch (permission or question) turns its session red, because the hook
/// holds the terminal prompt back while the notch asks.
final class SessionStore: ObservableObject {
    static let shared = SessionStore()

    @Published private(set) var sessions: [ClaudeSession] = []
    /// Finished turns the user has already looked at. They turn grey.
    @Published private(set) var acknowledged: Set<String> = []

    private let directory: URL
    private let registryDirectory: URL
    private let transcripts = TranscriptReader()
    private var watcher: DirectoryWatcher?
    private var registryWatcher: DirectoryWatcher?
    private var refreshTimer: Timer?
    private var reloadScheduled = false
    private var lastDisplaySnapshot: [String] = []
    private var bag = Set<AnyCancellable>()

    init(
        directory: URL = NotchPaths.sessionsDirectory,
        registryDirectory: URL = NotchPaths.claudeSessions
    ) {
        self.directory = directory
        self.registryDirectory = registryDirectory
    }

    func start() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reload()
        watcher = DirectoryWatcher(url: directory) { [weak self] in self?.scheduleReload() }
        attachRegistryWatcherIfNeeded()
        // Safety net: drops closed sessions, expires old `.done` dots and heals stale red even without events.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reload() }
        // A request appearing or disappearing in the notch changes the colours.
        ClaudeService.shared.$pendingSessions
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reload() } }
            .store(in: &bag)
    }

    private func attachRegistryWatcherIfNeeded() {
        guard registryWatcher == nil, FileManager.default.fileExists(atPath: registryDirectory.path) else { return }
        registryWatcher = DirectoryWatcher(url: registryDirectory) { [weak self] in self?.scheduleReload() }
    }

    private func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            self.reload()
        }
    }

    func reload() {
        attachRegistryWatcherIfNeeded()
        let pending = ClaudeService.shared.pendingSessions
        let now = Date()
        let loaded = SessionLoader.load(directory: directory, registry: SessionRegistry.load(directory: registryDirectory), now: now).map { raw in
            var session = SessionLoader.heal(raw, transcriptActivity: transcripts.lastActivity(for: raw.sessionId))
            if session.title == nil || session.title?.isEmpty == true {
                session.title = transcripts.customTitle(for: session.sessionId)
            }
            // Prefer recent tail prompt, then hook-captured prompt (survives multi-MB turns), then transcript head/cache fallback.
            session.activity = transcripts.tailPrompt(for: session.sessionId)
                ?? session.prompt
                ?? transcripts.lastPrompt(for: session.sessionId)
            session.tool = transcripts.lastTool(for: session.sessionId)
            if pending.contains(session.sessionId) { session.status = .blocked }
            return session
        }
        let live = Set(loaded.map(SessionLoader.attentionKey(for:)))
        let kept = acknowledged.intersection(live)
        if kept != acknowledged { acknowledged = kept }

        let sorted = SessionLoader.sort(loaded) { self.displayStatus($0, now: now) }
        let snapshot = sorted.map { "\($0.sessionId):\(self.displayStatus($0, now: now).rawValue)" }
        if sorted != sessions {
            lastDisplaySnapshot = snapshot
            sessions = sorted
        } else if snapshot != lastDisplaySnapshot {
            // e.g. a `.done` session expired to `.ready` after 5 minutes without changing sort order
            lastDisplaySnapshot = snapshot
            objectWillChange.send()
        }
        if self === Self.shared { ClaudeService.shared.updateCodeWaiting(sorted, now: now) }
    }

    /// What the dot shows: an acknowledged finished turn falls back to grey.
    func displayStatus(_ s: ClaudeSession, now: Date = Date()) -> SessionStatus {
        if s.status == .done && acknowledged.contains(SessionLoader.attentionKey(for: s)) { return .ready }
        // Fertige Antwort, die niemand angeklickt hat: nach 5 Minuten nicht mehr in der Notch anzeigen
        if s.status == .done && now.timeIntervalSince(s.updatedAt) > 300 { return .ready }
        return s.status
    }

    /// The compact notch only shows the dots while something is going on.
    var hasActivity: Bool {
        sessions.contains { displayStatus($0) != .ready }
    }

    func acknowledge(_ s: ClaudeSession) {
        guard s.status == .done else { return }
        acknowledged.insert(SessionLoader.attentionKey(for: s))
    }

    func acknowledgeAll() {
        for s in sessions where s.status == .done { acknowledge(s) }
    }

    /// Click on a session: show its open request, otherwise bring its terminal forward.
    func open(_ s: ClaudeSession) {
        acknowledge(s)
        if ClaudeService.shared.showPending(for: s.sessionId) { return }
        if let pid = SessionRegistry.load()[s.sessionId]?.pid {
            TerminalFocus.activateApp(owning: pid)
        }
    }
}

/// Minimal vnode watcher for a single directory.
final class DirectoryWatcher {
    private let source: DispatchSourceFileSystemObject

    init?(url: URL, onChange: @escaping () -> Void) {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { onChange() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }
}

/// Bereits verbundene Claude-Code-Hooks auf den aktuellen Stand bringen (neue Ereignisse wie
/// StopFailure/SubagentStart), ohne dass man „Mit Claude Code verbinden“ erneut klicken muss.
/// Läuft nur, wenn Notch Island schon eingetragen ist – sonst wird nichts angefasst.
enum ClaudeHookMigration {
    /// Bis 2.0 gab der Hook eine Freigabe nach 10 Minuten auf – danach fehlte sie in der Insel.
    static func permissionTimeoutIsOld(_ raw: String) -> Bool {
        guard let cfg = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let groups = (cfg["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]] else { return false }
        return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.contains {
            ($0["command"] as? String ?? "").contains("notch-mcp --hook permission") && (($0["timeout"] as? NSNumber)?.intValue ?? 0) <= 600
        }
    }

    static func runIfNeeded() {
        DispatchQueue.global(qos: .utility).async {
            let settings = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
            guard let raw = try? String(contentsOf: settings, encoding: .utf8),
                  raw.contains("notch-mcp"), raw.contains("--hook session"),
                  !raw.contains("\"StopFailure\"") || !raw.contains("\"SubagentStart\"") || permissionTimeoutIsOld(raw)
            else { return }
            let exe = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/notch-mcp")
            guard FileManager.default.isExecutableFile(atPath: exe.path) else { return }
            let p = Process()
            p.executableURL = exe
            p.arguments = ["--install-claude-code"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                DevBridge.log("Claude-Code-Hooks aktualisiert (Status \(p.terminationStatus))")
            } catch {
                DevBridge.log("Claude-Code-Hooks aktualisieren fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }
}
