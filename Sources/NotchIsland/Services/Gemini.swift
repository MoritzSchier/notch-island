import AppKit
import SwiftUI
import Combine
import ApplicationServices

// MARK: - Pfade

enum GeminiPaths {
    static var geminiHome: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
    }

    static var notchHome: URL {
        geminiHome.appendingPathComponent("notch")
    }

    static var sessionsDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["NOTCH_GEMINI_SESSIONS_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return notchHome.appendingPathComponent("sessions")
    }

    static var antigravityHooks: URL {
        if let custom = ProcessInfo.processInfo.environment["NOTCH_ANTIGRAVITY_HOOKS"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return geminiHome.appendingPathComponent("config/hooks.json")
    }

    static var antigravityMCP: URL {
        if let custom = ProcessInfo.processInfo.environment["NOTCH_ANTIGRAVITY_MCP"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return geminiHome.appendingPathComponent("config/mcp_config.json")
    }

    static var geminiCLISettings: URL {
        if let custom = ProcessInfo.processInfo.environment["NOTCH_GEMINI_SETTINGS"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return geminiHome.appendingPathComponent("settings.json")
    }
}

// MARK: - Sitzungsmodell (Antigravity & Gemini CLI gemeinsam)

struct GeminiSession: Codable, Sendable, Identifiable, Equatable {
    enum Kind: String, Codable, Sendable {
        case antigravity
        case cli
    }

    var sessionId: String
    var kind: Kind
    var status: SessionStatus
    var project: String
    var cwd: String
    var prompt: String?
    var tool: String?
    var message: String?
    var title: String?
    var transcriptPath: String?
    var pid: Int?
    var startedAt: Date
    var updatedAt: Date

    var id: String { sessionId }

    var sourceLabel: String {
        switch kind {
        case .antigravity: return "Antigravity"
        case .cli: return "Gemini CLI"
        }
    }

    var displayName: String {
        if let title, !title.isEmpty { return title }
        return project.isEmpty ? sourceLabel : project
    }

    func runtime(now: Date = Date()) -> TimeInterval {
        max(0, now.timeIntervalSince(startedAt))
    }
}

// MARK: - Loader & Selbstheilung

enum GeminiSessionLoader {
    static let healGrace: TimeInterval = 2
    /// Antigravity-Unterhaltungen ohne Aktivität nach 12 Stunden ausblenden.
    static let antigravityIdleTTL: TimeInterval = 12 * 3600

    static func isAntigravityAppRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Const.antigravityBundle).isEmpty
    }

    static func load(
        directory: URL,
        now: Date = Date(),
        pruneStaleFiles: Bool = true,
        isAlive: (Int) -> Bool = SessionLoader.processIsAlive,
        antigravityRunning: () -> Bool = isAntigravityAppRunning
    ) -> [GeminiSession] {
        let fm = FileManager.default
        let decoder = SessionCoding.decoder()
        let files = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let agyUp = antigravityRunning()
        var sessions: [GeminiSession] = []

        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  var session = try? decoder.decode(GeminiSession.self, from: data)
            else { continue }

            switch session.kind {
            case .cli:
                if let pid = session.pid, pid > 0, !isAlive(pid) {
                    if pruneStaleFiles { try? fm.removeItem(at: url) }
                    continue
                }
            case .antigravity:
                let pidAlive = session.pid.map { $0 > 0 && isAlive($0) } ?? false
                if !agyUp && !pidAlive {
                    if pruneStaleFiles { try? fm.removeItem(at: url) }
                    continue
                }
                if (session.status == .ready || session.status == .done),
                   now.timeIntervalSince(session.updatedAt) > antigravityIdleTTL {
                    if pruneStaleFiles { try? fm.removeItem(at: url) }
                    continue
                }
            }

            session = heal(session)
            sessions.append(session)
        }

        return sort(sessions)
    }

    /// Heilt eine blockierte Session, sobald das Transkript weitergeschrieben wurde (z. B. Antwort in Antigravity/Terminal).
    static func heal(_ session: GeminiSession, transcriptModified: Date? = nil) -> GeminiSession {
        let mod: Date? = transcriptModified ?? session.transcriptPath.flatMap { path in
            let u = URL(fileURLWithPath: path)
            return (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        guard session.status == .blocked,
              let activity = mod,
              activity > session.updatedAt.addingTimeInterval(healGrace)
        else { return session }

        var healed = session
        healed.status = .working
        healed.message = nil
        healed.updatedAt = activity
        return healed
    }

    static func sort(
        _ sessions: [GeminiSession],
        displayStatus: ((GeminiSession) -> SessionStatus)? = nil
    ) -> [GeminiSession] {
        sessions.sorted { lhs, rhs in
            let lp = (displayStatus?(lhs) ?? lhs.status).priority
            let rp = (displayStatus?(rhs) ?? rhs.status).priority
            if lp != rp { return lp < rp }
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.sessionId < rhs.sessionId
        }
    }

    static func attentionKey(for session: GeminiSession) -> String {
        "\(session.sessionId)|\(session.status.rawValue)|\(Int(session.updatedAt.timeIntervalSince1970))"
    }
}

// MARK: - Live-Store für Antigravity + Gemini CLI

final class GeminiSessionStore: ObservableObject {
    static let shared = GeminiSessionStore()

    @Published private(set) var sessions: [GeminiSession] = []
    @Published private(set) var acknowledged: Set<String> = []

    private let directory: URL
    private var watcher: DirectoryWatcher?
    private var refreshTimer: Timer?
    private var reloadScheduled = false
    private var lastDisplaySnapshot: [String] = []
    private var bag = Set<AnyCancellable>()

    init(directory: URL = GeminiPaths.sessionsDirectory) {
        self.directory = directory
    }

    func start() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reload()
        watcher = DirectoryWatcher(url: directory) { [weak self] in self?.scheduleReload() }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reload() }
        ClaudeService.shared.$pendingGeminiSessions
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reload() } }
            .store(in: &bag)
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
        let pending = ClaudeService.shared.pendingGeminiSessions
        let now = Date()
        let loaded = GeminiSessionLoader.load(directory: directory, now: now).map { raw in
            var s = raw
            if pending.contains(s.sessionId) { s.status = .blocked }
            return s
        }
        let live = Set(loaded.map(GeminiSessionLoader.attentionKey(for:)))
        let kept = acknowledged.intersection(live)
        if kept != acknowledged { acknowledged = kept }

        let sorted = GeminiSessionLoader.sort(loaded) { self.displayStatus($0, now: now) }
        let snapshot = sorted.map { "\($0.sessionId):\(self.displayStatus($0, now: now).rawValue)" }
        if sorted != sessions {
            lastDisplaySnapshot = snapshot
            sessions = sorted
        } else if snapshot != lastDisplaySnapshot {
            lastDisplaySnapshot = snapshot
            objectWillChange.send()
        }
    }

    func displayStatus(_ s: GeminiSession, now: Date = Date()) -> SessionStatus {
        if s.status == .done && acknowledged.contains(GeminiSessionLoader.attentionKey(for: s)) { return .ready }
        if s.status == .done && now.timeIntervalSince(s.updatedAt) > 300 { return .ready }
        return s.status
    }

    var hasActivity: Bool {
        sessions.contains { displayStatus($0) != .ready }
    }

    func acknowledge(_ s: GeminiSession) {
        guard s.status == .done else { return }
        acknowledged.insert(GeminiSessionLoader.attentionKey(for: s))
    }

    func acknowledgeAll() {
        for s in sessions where s.status == .done { acknowledge(s) }
    }

    func open(_ s: GeminiSession) {
        acknowledge(s)
        if ClaudeService.shared.showPending(for: s.sessionId) { return }
        focusSession(s)
    }

    func focusSession(_ s: GeminiSession) {
        switch s.kind {
        case .antigravity:
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Const.antigravityBundle) != nil {
                AppInfo.activate(Const.antigravityBundle)
                return
            }
            if let pid = s.pid, TerminalFocus.activateApp(owning: pid) { return }
        case .cli:
            if let pid = s.pid, TerminalFocus.activateApp(owning: pid) { return }
        }
    }
}

// MARK: - GeminiService (Gemini.app Desktop-Erkennung, MCP „notch_status“ & URL „notchisland://gemini“)

final class GeminiService: ObservableObject {
    static let shared = GeminiService()

    @Published private(set) var current: ClaudeTask?
    @Published private(set) var history: [ClaudeTask] = []
    @Published var desktopSessions: [DesktopSession] = []
    var lastAXPrompts: [PermissionScanner.Found] = []

    private let queue = DispatchQueue(label: "notch.gemini", qos: .utility)
    private var polling = false
    private var negatives = 0
    private var missingSince: Date?
    private var incompleteSince: Date?
    private var manualAX: Set<pid_t> = []
    private var timer: Timer?

    var primaryMode: ClaudePrimaryMode {
        get { ClaudePrimaryMode(rawValue: UserDefaults.standard.string(forKey: Prefs.geminiPrimary) ?? "auto") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Prefs.geminiPrimary); objectWillChange.send() }
    }

    var isPrimary: Bool {
        switch primaryMode {
        case .off: return false
        case .always: return true
        case .auto:
            guard let c = current else { return false }
            return c.isBig
        }
    }

    var visibleSessions: [DesktopSession] {
        let now = Date()
        return desktopSessions
            .filter { $0.state != .done || now.timeIntervalSince($0.updatedAt) < 600 }
            .sorted { ($0.state.rawValue, -$0.updatedAt.timeIntervalSince1970) < ($1.state.rawValue, -$1.updatedAt.timeIntervalSince1970) }
    }

    var activeSessionCount: Int { desktopSessions.filter { $0.state != .done }.count }

    static let stopWords = ["stop response", "stop generating", "antwort stoppen", "antwort anhalten",
                            "generierung stoppen", "stoppen", "stopp", "stop"]

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        guard Prefs.on(Prefs.detectGemini), AXIsProcessTrusted(), !polling else { return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Const.geminiBundle).first else {
            if current?.source == .desktop { finish(.done, silent: true) }
            if !lastAXPrompts.isEmpty {
                lastAXPrompts = []
                ClaudeService.shared.refreshPromptQueue()
            }
            return
        }
        polling = true
        let pid = app.processIdentifier
        queue.async { [weak self] in
            guard let self else { return }
            let r = self.detectGenerating(pid: pid)
            DispatchQueue.main.async {
                self.polling = false
                self.applyDetection(r.generating || !r.permissions.isEmpty, complete: r.complete)
                self.updateDesktopSessions(r.windows)
                self.lastAXPrompts = r.permissions
                ClaudeService.shared.refreshPromptQueue()
            }
        }
    }

    private func applyDetection(_ generating: Bool, complete: Bool) {
        if generating {
            negatives = 0
            missingSince = nil
            incompleteSince = nil
            if current == nil {
                current = ClaudeTask(source: .desktop, title: tr("Gemini denkt nach …"), state: .running)
            }
        } else if current?.source == .desktop {
            guard complete else {
                if incompleteSince == nil { incompleteSince = Date() }
                if Date().timeIntervalSince(incompleteSince ?? Date()) > ClaudeService.unreadableTimeout {
                    finish(.done, silent: true)
                }
                return
            }
            incompleteSince = nil
            negatives += 1
            if missingSince == nil { missingSince = Date() }
            if negatives >= 3, Date().timeIntervalSince(missingSince ?? Date()) >= ClaudeService.doneAfter {
                finish(.done)
            }
        }
    }

    private struct Detection {
        var generating = false
        var complete = true
        var permissions: [PermissionScanner.Found] = []
        var windows: [ClaudeService.DesktopWindowState] = []
    }

    private func detectGenerating(pid: pid_t) -> Detection {
        let app = AXUIElementCreateApplication(pid)
        if !manualAX.contains(pid) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            manualAX.insert(pid)
        }
        AXUIElementSetMessagingTimeout(app, 0.4)
        var r = Detection()
        guard let windows = AX.attr(app, kAXWindowsAttribute as String) as? [AXUIElement] else { r.complete = false; return r }
        var visited = 0
        for win in windows {
            var stack = [win]
            var permCandidates: [AXUIElement] = []
            var winGenerating = false
            while let el = stack.popLast() {
                guard visited < ClaudeService.scanLimit else { r.complete = false; break }
                visited += 1
                let role = AX.string(el, kAXRoleAttribute as String)
                if role == (kAXButtonRole as String) {
                    let short = PermissionScanner.label(of: el)
                    let label = [AX.string(el, kAXDescriptionAttribute as String),
                                 AX.string(el, kAXTitleAttribute as String),
                                 AX.string(el, kAXHelpAttribute as String)]
                        .compactMap { $0 }.joined(separator: " ").lowercased()
                    if !winGenerating, !label.isEmpty, Self.stopWords.contains(where: { label.contains($0) }),
                       !label.contains("kamera"), !label.contains("camera"), !label.contains("freigabe"),
                       !label.contains("sharing"), !label.contains("aufnahme"), !label.contains("recording"), !label.contains("live") {
                        winGenerating = true
                        r.generating = true
                    }
                    if PermissionScanner.role(for: short) != nil { permCandidates.append(el) }
                    continue
                }
                stack.append(contentsOf: AX.children(el))
            }
            var perms = permCandidates.isEmpty ? [] : PermissionScanner.buildAll(from: permCandidates)
            for i in perms.indices {
                perms[i].window = win
                perms[i].bundleID = Const.geminiBundle
                var p = perms[i].prompt
                p.provider = .gemini
                p.source = "Gemini"
                perms[i] = PermissionScanner.Found(prompt: p, elements: perms[i].elements, window: win, bundleID: Const.geminiBundle)
            }
            r.permissions += perms
            r.windows.append(.init(window: win, title: AX.string(win, kAXTitleAttribute as String) ?? "",
                                   generating: winGenerating, waiting: !perms.isEmpty))
        }
        if visited == 0 { r.complete = false }
        return r
    }

    private func updateDesktopSessions(_ wins: [ClaudeService.DesktopWindowState]) {
        var seen = Set<String>()
        for w in wins {
            let name = (w.title.isEmpty || w.title == "Gemini") ? "Gemini" : w.title
            let id = "gemini-desktop:" + name
            seen.insert(id)
            let existing = desktopSessions.first { $0.id == id }
            guard w.generating || w.waiting || existing != nil else { continue }
            var s = existing ?? DesktopSession(id: id, name: name, state: .running)
            let newState: DesktopSession.State = w.waiting ? .waiting : (w.generating ? .running : .done)
            if s.state == .done && newState != .done { s.startedAt = Date() }
            if newState != s.state || s.window == nil {
                s.state = newState
                s.activity = newState == .waiting ? tr("Wartet auf deine Antwort") : (newState == .running ? tr("Schreibt eine Antwort …") : tr("Fertig"))
                s.updatedAt = Date()
            }
            s.window = w.window
            if let i = desktopSessions.firstIndex(where: { $0.id == s.id }) {
                if desktopSessions[i] != s || desktopSessions[i].window == nil { desktopSessions[i] = s }
            } else {
                desktopSessions.append(s)
            }
        }
        for i in desktopSessions.indices where !seen.contains(desktopSessions[i].id) && desktopSessions[i].state != .done {
            desktopSessions[i].state = .done
            desktopSessions[i].updatedAt = Date()
        }
        let now = Date()
        desktopSessions.removeAll { $0.state == .done && now.timeIntervalSince($0.updatedAt) > 1800 }
    }

    func focus(_ s: DesktopSession) {
        if let w = s.window {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        AppInfo.activate(Const.geminiBundle)
    }

    func finish(_ state: ClaudeTask.State, silent: Bool = false, title: String? = nil) {
        guard var t = current else { return }
        t.state = state
        if !t.steps.isEmpty { t.currentStep = state == .done ? t.steps.count : t.currentStep }
        if state == .done { t.progress = 1 }
        t.finishedAt = Date()
        if let title { t.title = title }
        if t.source == .desktop { t.title = state == .error ? tr("Fehler") : tr("Antwort fertig") }
        current = nil
        negatives = 0
        missingSince = nil
        incompleteSince = nil
        history.insert(t, at: 0)
        if history.count > 12 { history.removeLast(history.count - 12) }
        guard !silent else { return }

        let elapsed = formatDuration((t.finishedAt ?? Date()).timeIntervalSince(t.startedAt))
        let targetBundle = t.source == .desktop ? Const.geminiBundle : Self.preferredGeminiBundle
        let front = AppInfo.frontmost == targetBundle
        let failed = state == .error
        if !front && !failed && Opt.on(Opt.geminiSound) { NSSound(named: "Tink")?.play() }
        let sub = t.source == .desktop ? tr("Antwort bereit · \(elapsed)") : (t.detail ?? tr("Fertig · \(elapsed)"))
        IslandModel.shared.show(Toast(
            symbol: failed ? "exclamationmark.triangle.fill" : "sparkles",
            tint: failed ? .red : .gemini,
            title: failed ? tr("Gemini: Problem aufgetreten") : (t.source == .desktop ? tr("Gemini ist fertig") : t.title),
            subtitle: sub,
            trailing: failed ? .none : .check,
            duration: front ? 3.5 : 6,
            onTap: { AppInfo.activate(targetBundle) }
        ))
    }

    static var preferredGeminiBundle: String {
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Const.antigravityBundle) != nil {
            return Const.antigravityBundle
        }
        return Const.geminiBundle
    }

    // MARK: Externe Meldungen (MCP / URL)

    func handleExternal(_ d: [String: Any]) {
        let state = ClaudeTask.State(rawValue: (d["state"] as? String ?? "running").lowercased()) ?? .running
        let src = ClaudeTask.Source(rawValue: d["source"] as? String ?? "mcp") ?? .mcp
        let title = (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let detail = ((d["detail"] as? String) ?? (d["activity"] as? String)).flatMap { $0.isEmpty ? nil : $0 }
        let progress = Self.number(d["progress"]).map { $0 > 1 ? $0 / 100 : $0 }
        let steps = (d["steps"] as? [Any])?.compactMap { $0 as? String }
        var stepIndex = Self.number(d["step"]).map { Int($0) - 1 }
        if stepIndex == nil, let s = d["step"] as? String, let st = steps ?? current?.steps, let i = st.firstIndex(of: s) { stepIndex = i }

        switch state {
        case .running, .waiting:
            let wasPrimary = isPrimary
            if current == nil || current?.source == .desktop {
                current = ClaudeTask(source: src, title: title ?? tr("Gemini arbeitet …"),
                                     detail: detail, progress: progress, state: state,
                                     startedAt: current?.startedAt ?? Date())
            } else {
                if let title { current?.title = title }
                if let detail { current?.detail = detail }
                if let progress { current?.progress = progress }
                current?.state = state
            }
            if let steps, !steps.isEmpty { current?.steps = steps; if current?.currentStep == nil { current?.currentStep = 0 } }
            if let stepIndex { current?.currentStep = max(0, stepIndex) }
            if let line = detail ?? (stepIndex.flatMap { i in current?.steps.indices.contains(i) == true ? current?.steps[i] : nil }),
               current?.log.last?.text != line {
                current?.log.append(.init(date: Date(), text: line))
                if (current?.log.count ?? 0) > 30 { current?.log.removeFirst() }
            }
            if !wasPrimary && isPrimary && IslandModel.shared.isExpanded {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { IslandModel.shared.tab = .gemini }
            }
            if state == .waiting {
                IslandModel.shared.show(Toast(symbol: "hand.raised.fill", tint: .yellow, title: tr("Gemini wartet auf dich"),
                                              subtitle: detail ?? title, duration: 6,
                                              onTap: { AppInfo.activate(Self.preferredGeminiBundle) }))
            }
        case .done, .error:
            if current == nil {
                current = ClaudeTask(source: src, title: title ?? "Gemini", detail: detail, state: .running)
            }
            if let detail { current?.detail = detail }
            finish(state, title: title)
        }
    }

    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.replacingOccurrences(of: ",", with: ".")) }
        return nil
    }

    func demo() {
        let steps = [tr("Workspace analysieren"), tr("Änderungen planen"), tr("Code anpassen"), tr("Tests ausführen")]
        handleExternal(["state": "running", "title": "Feature-Implementierung", "detail": "Analysiere Dateien …", "steps": steps, "step": 1])
        for (i, step) in [tr("Plane Architektur …"), tr("Passe Module an …"), tr("Führe Test-Suite aus …")].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i + 1) * 2.5) {
                self.handleExternal(["state": "running", "detail": step, "step": i + 2])
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 11) {
            self.handleExternal(["state": "done", "title": "Implementierung fertig", "detail": "Alle Tests grün"])
        }
    }

    // MARK: Verbindungsstatus & Einrichtung

    static var antigravityIsInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Const.antigravityBundle) != nil
            || FileManager.default.fileExists(atPath: GeminiPaths.geminiHome.appendingPathComponent("antigravity").path)
            || FileManager.default.fileExists(atPath: GeminiPaths.geminiHome.appendingPathComponent("config").path)
    }

    static var geminiAppIsInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Const.geminiBundle) != nil
    }

    static var geminiCLIIsInstalled: Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: GeminiPaths.geminiCLISettings.path) { return true }
        for path in ["/opt/homebrew/bin/gemini", "/usr/local/bin/gemini"] where fm.isExecutableFile(atPath: path) {
            return true
        }
        return false
    }

    static func antigravityIsConnected() -> Bool {
        let txt = (try? String(contentsOf: GeminiPaths.antigravityHooks, encoding: .utf8)) ?? ""
        return txt.contains("notch-mcp") && txt.contains("antigravity")
    }

    static func geminiCLIIsConnected() -> Bool {
        let txt = (try? String(contentsOf: GeminiPaths.geminiCLISettings, encoding: .utf8)) ?? ""
        return txt.contains("notch-mcp") && txt.contains("gemini-cli")
    }

    @discardableResult
    static func connectAntigravity() -> String {
        runInstaller(flag: "--install-antigravity")
    }

    @discardableResult
    static func connectGeminiCLI() -> String {
        runInstaller(flag: "--install-gemini-cli")
    }

    private static func runInstaller(flag: String) -> String {
        let exe = Bundle.main.bundlePath + "/Contents/MacOS/notch-mcp"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: exe)
        task.arguments = [flag]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            task.waitUntilExit()
            return (String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return tr("Fehler: \(error.localizedDescription)")
        }
    }
}

/// Aktualisiert bereits verbundene Antigravity- bzw. Gemini-CLI-Hooks automatisch beim App-Start,
/// falls der Pfad oder das Hook-Schema aktualisiert wurde.
enum GeminiHookMigration {
    static func runIfNeeded() {
        DispatchQueue.global(qos: .utility).async {
            let exe = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/notch-mcp")
            guard FileManager.default.isExecutableFile(atPath: exe.path) else { return }

            if let raw = try? String(contentsOf: GeminiPaths.antigravityHooks, encoding: .utf8),
               raw.contains("notch-mcp"), !raw.contains("antigravity-question") {
                _ = GeminiService.connectAntigravity()
            }
            if let raw = try? String(contentsOf: GeminiPaths.geminiCLISettings, encoding: .utf8),
               raw.contains("notch-mcp"), !raw.contains("gemini-cli-permission") {
                _ = GeminiService.connectGeminiCLI()
            }
        }
    }
}
