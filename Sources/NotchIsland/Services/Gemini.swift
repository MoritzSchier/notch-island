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
                // Ist der ursprüngliche Antigravity-Prozess gestorben (z. B. Neustart/Absturz),
                // darf eine alte „working“-Session nicht dauerhaft gelb hängen bleiben.
                if session.status == .working, let pid = session.pid, pid > 0, !pidAlive {
                    session.status = .ready
                    session.tool = nil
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
    var lastButtonLabels: [String] = []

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

    static let stopWords = ["stop response", "stop generating", "cancel response", "antwort stoppen",
                            "antwort anhalten", "antwort abbrechen", "generierung stoppen", "generierung anhalten",
                            "stoppen", "stopp", "stop"]

    static let stopIdentifiers = ["stop_response", "stopresponse", "stop-response", "stop_button",
                                  "stopbutton", "chat_input_stop", "processing_timeline_stop"]

    /// Bereinigt Titel aus `AXWebArea` / `AXWindow` der Gemini-App (z. B. „Reiseplan - Gemini“ → „Reiseplan“).
    static func cleanChatTitle(_ raw: String?) -> String? {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        for suffix in [" - Gemini", " — Gemini", " – Gemini", " | Gemini"] {
            if t.hasSuffix(suffix) {
                t = String(t.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        if t.isEmpty || t.caseInsensitiveCompare("Gemini") == .orderedSame { return nil }
        return t
    }

    /// Erkennt Stopp-Knöpfe in der nativen macOS Gemini-App anhand von Beschreibung/Titel/Hilfe oder `AXIdentifier`.
    static func isStopControl(label: String, identifier: String?) -> Bool {
        let id = (identifier ?? "").lowercased()
        if !id.isEmpty, stopIdentifiers.contains(where: { id.contains($0) }) { return true }
        let low = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !low.isEmpty, stopWords.contains(where: { low.contains($0) }) else { return false }
        let excluded = ["kamera", "camera", "freigabe", "sharing", "aufnahme", "recording",
                        "live", "mikrofon", "microphone", "diktat", "dictation"]
        return !excluded.contains(where: { low.contains($0) })
    }

    /// Erkennt aktive Generierungs-/Streaming-Signale (`AXProgressIndicator`, `AXApplicationStatus`, `AXDocumentArticle`).
    static func isGeneratingIndicator(role: String?, subrole: String?, description: String?, value: String?) -> Bool {
        let isCandidate = role == (kAXProgressIndicatorRole as String)
            || subrole == "AXApplicationStatus"
            || subrole == "AXDocumentArticle"
        guard isCandidate else { return false }
        let combined = [description, value].compactMap { $0 }.joined(separator: " ").lowercased()
        guard !combined.isEmpty else { return false }
        let phrases = ["denkt nach", "thinking", "wird generiert", "generating",
                       "antwortet", "responding", "wird gestreamt", "streaming",
                       "gemini arbeitet", "gemini is thinking", "gemini is responding"]
        return phrases.contains(where: { combined.contains($0) })
    }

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
                let sidebarActive = r.windows.flatMap(\.sidebarChats)
                let activeTitle: String? = sidebarActive.first(where: { $0.waiting })?.title
                    ?? sidebarActive.first(where: { $0.generating })?.title
                    ?? r.windows.first(where: { $0.mainGenerating || $0.waiting })?.title
                    ?? r.windows.first(where: { $0.generating || $0.waiting })?.title
                let activeCount = max(sidebarActive.count, r.windows.filter { $0.generating || $0.waiting }.count)
                self.applyDetection(r.generating || !r.permissions.isEmpty,
                                    complete: r.complete, visited: r.visited, windowTitle: activeTitle, activeCount: activeCount)
                self.updateDesktopSessions(r.windows)
                self.lastAXPrompts = r.permissions
                ClaudeService.shared.refreshPromptQueue()
            }
        }
    }

    private func applyDetection(_ generating: Bool, complete: Bool, visited: Int, windowTitle: String? = nil, activeCount: Int = 1) {
        if generating {
            if let m = missingSince {
                DevBridge.log("Gemini-Stopp/Status wieder da nach \(String(format: "%.1f", Date().timeIntervalSince(m))) s, Antwort läuft weiter")
            }
            negatives = 0
            missingSince = nil
            incompleteSince = nil
            let cleanTitle = Self.cleanChatTitle(windowTitle)
            let multiDetail: String? = activeCount > 1 ? tr("\(activeCount) Chats aktiv") : nil
            if current == nil {
                DevBridge.log("Gemini-App aktiv erkannt (\(visited) Elemente) · Titel=\(cleanTitle ?? "Gemini")")
                current = ClaudeTask(source: .desktop, title: cleanTitle ?? tr("Gemini denkt nach …"), detail: multiDetail, state: .running)
            } else if current?.source == .desktop {
                if let cleanTitle, current?.title == tr("Gemini denkt nach …") || current?.title != cleanTitle {
                    current?.title = cleanTitle
                }
                if current?.detail != multiDetail { current?.detail = multiDetail }
            }
        } else if current?.source == .desktop {
            guard complete else {
                if incompleteSince == nil {
                    incompleteSince = Date()
                    DevBridge.log("Gemini-App nicht lesbar (\(visited) Elemente), zählt nicht als fertig")
                }
                if Date().timeIntervalSince(incompleteSince ?? Date()) > ClaudeService.unreadableTimeout {
                    DevBridge.log("Gemini-App seit \(Int(ClaudeService.unreadableTimeout)) s nicht lesbar, Aufgabe still beendet")
                    finish(.done, silent: true)
                }
                return
            }
            incompleteSince = nil
            negatives += 1
            if missingSince == nil {
                missingSince = Date()
                DevBridge.log("Gemini-Stopp weg (\(visited) Elemente)")
            }
            if negatives >= 3, Date().timeIntervalSince(missingSince ?? Date()) >= ClaudeService.doneAfter {
                DevBridge.log("Gemini fertig nach \(negatives) Scans ohne Stopp-Knopf (\(visited) Elemente)")
                finish(.done)
            }
        }
    }

    private struct Detection {
        var generating = false
        var complete = true
        var visited = 0
        var permissions: [PermissionScanner.Found] = []
        var windows: [ClaudeService.DesktopWindowState] = []
    }

    /// Sammelt alle normalen Fenster plus schwebende Quick-Prompt-Panels der Gemini-App (dedupliziert).
    private static func collectWindows(for app: AXUIElement) -> [AXUIElement]? {
        let list = AX.attr(app, kAXWindowsAttribute as String) as? [AXUIElement]
        var extras: [AXUIElement] = []
        for attr in [kAXFocusedWindowAttribute as String, kAXMainWindowAttribute as String] {
            if let ref = AX.attr(app, attr), CFGetTypeID(ref) == AXUIElementGetTypeID() {
                extras.append(ref as! AXUIElement)
            }
        }
        if list == nil && extras.isEmpty { return nil }
        var merged = list ?? []
        for w in extras where !merged.contains(where: { CFEqual($0, w) }) {
            merged.append(w)
        }
        return merged
    }

    private func detectGenerating(pid: pid_t) -> Detection {
        let app = AXUIElementCreateApplication(pid)
        if !manualAX.contains(pid) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            manualAX.insert(pid)
        }
        AXUIElementSetMessagingTimeout(app, 0.4)
        var r = Detection()
        guard let windows = Self.collectWindows(for: app) else { r.complete = false; return r }
        var visited = 0
        var labels: [String] = []
        for win in windows {
            var stack: [(el: AXUIElement, inSidebar: Bool)] = [(win, false)]
            var permCandidates: [AXUIElement] = []
            var winMainGenerating = false
            var winSidebarChats: [ClaudeService.DesktopChatState] = []
            var webAreaTitle: String?
            while let item = stack.popLast() {
                guard visited < ClaudeService.scanLimit else { r.complete = false; break }
                visited += 1
                let el = item.el
                let role = AX.string(el, kAXRoleAttribute as String)
                if role == "AXWebArea" {
                    if webAreaTitle == nil, let t = Self.cleanChatTitle(AX.string(el, kAXTitleAttribute as String)) {
                        webAreaTitle = t
                    }
                    stack.append(contentsOf: AX.children(el).reversed().map { ($0, item.inSidebar) })
                    continue
                }
                var inSidebar = item.inSidebar
                if role == (kAXGroupRole as String) || role == (kAXProgressIndicatorRole as String) {
                    let subrole = AX.string(el, kAXSubroleAttribute as String)
                    if !inSidebar && subrole == "AXLandmarkComplementary" { inSidebar = true }
                    if !winMainGenerating {
                        let desc = AX.string(el, kAXDescriptionAttribute as String)
                        let val = AX.string(el, kAXValueAttribute as String)
                            ?? (subrole == "AXApplicationStatus"
                                ? AX.children(el).compactMap { AX.string($0, kAXValueAttribute as String) }.first
                                : nil)
                        if Self.isGeneratingIndicator(role: role, subrole: subrole, description: desc, value: val) {
                            winMainGenerating = true
                            r.generating = true
                        }
                        // SwiftUI-Custom-Controls (AXGroup mit AXIdentifier „stop…“)
                        if !winMainGenerating, role == (kAXGroupRole as String),
                           let ident = AX.string(el, kAXIdentifierAttribute as String),
                           Self.isStopControl(label: "", identifier: ident) {
                            winMainGenerating = true
                            r.generating = true
                        }
                    }
                    stack.append(contentsOf: AX.children(el).reversed().map { ($0, inSidebar) })
                    continue
                }
                if role == (kAXButtonRole as String) || role == (kAXCheckBoxRole as String) {
                    if inSidebar, role == (kAXButtonRole as String) {
                        if let chat = Self.inspectSidebarChatButton(el) {
                            if !winSidebarChats.contains(where: { $0.title == chat.title }) {
                                winSidebarChats.append(chat)
                            }
                            if chat.generating || chat.waiting { r.generating = true }
                        }
                        continue
                    }
                    let short = PermissionScanner.label(of: el)
                    let ident = AX.string(el, kAXIdentifierAttribute as String)
                    var parts = [AX.string(el, kAXDescriptionAttribute as String),
                                 AX.string(el, kAXTitleAttribute as String),
                                 AX.string(el, kAXHelpAttribute as String)].compactMap { $0 }
                    // SwiftUI-Buttons legen Text/Label häufig auf ein direktes Kind-Element (AXStaticText / AXImage)
                    if parts.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                        for child in AX.children(el).prefix(4) {
                            if let v = AX.string(child, kAXValueAttribute as String), !v.isEmpty { parts.append(v) }
                            if let d = AX.string(child, kAXDescriptionAttribute as String), !d.isEmpty { parts.append(d) }
                        }
                    }
                    let label = parts.joined(separator: " ")
                    let logLabel = !short.isEmpty ? short : (ident ?? label)
                    if !logLabel.isEmpty && labels.count < 300 { labels.append(logLabel) }
                    if !winMainGenerating, Self.isStopControl(label: label, identifier: ident) {
                        winMainGenerating = true
                        r.generating = true
                    }
                    if role == (kAXButtonRole as String), PermissionScanner.role(for: short) != nil { permCandidates.append(el) }
                    continue
                }
                stack.append(contentsOf: AX.children(el).reversed().map { ($0, inSidebar) })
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
            let winTitle = webAreaTitle ?? Self.cleanChatTitle(AX.string(win, kAXTitleAttribute as String)) ?? ""
            let winGenerating = winMainGenerating || winSidebarChats.contains(where: { $0.generating })
            let winWaiting = !perms.isEmpty || winSidebarChats.contains(where: { $0.waiting })
            r.windows.append(.init(window: win, title: winTitle,
                                   generating: winGenerating, waiting: winWaiting,
                                   mainGenerating: winMainGenerating, sidebarChats: winSidebarChats))
        }
        r.visited = visited
        if !windows.isEmpty && visited == 0 { r.complete = false }
        DispatchQueue.main.async { self.lastButtonLabels = labels }
        return r
    }

    private static func inspectSidebarChatButton(_ button: AXUIElement) -> ClaudeService.DesktopChatState? {
        var foundStatus: ClaudeService.SidebarChatStatus?
        var foundTitle: String?
        var stack: [(el: AXUIElement, inStatus: Bool)] = AX.children(button).reversed().map { ($0, false) }
        var seen = 0
        while let cur = stack.popLast(), seen < 16 {
            seen += 1
            let role = AX.string(cur.el, kAXRoleAttribute as String)
            let subrole = AX.string(cur.el, kAXSubroleAttribute as String)
            let isStatus = cur.inStatus || subrole == "AXApplicationStatus" || role == (kAXProgressIndicatorRole as String)
            if subrole == "AXApplicationStatus" || role == (kAXProgressIndicatorRole as String) {
                let d = AX.string(cur.el, kAXDescriptionAttribute as String) ?? ""
                if let st = ClaudeService.sidebarStatus(from: d) { foundStatus = st }
            }
            if role == (kAXStaticTextRole as String),
               let v = AX.string(cur.el, kAXValueAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !v.isEmpty {
                if isStatus {
                    if foundStatus == nil, let st = ClaudeService.sidebarStatus(from: v) { foundStatus = st }
                } else if foundTitle == nil {
                    foundTitle = v
                }
            }
            stack.append(contentsOf: AX.children(cur.el).reversed().map { ($0, isStatus) })
        }
        guard let status = foundStatus else { return nil }
        let title = cleanChatTitle(foundTitle)
            ?? cleanChatTitle(AX.string(button, kAXTitleAttribute as String))
            ?? "Gemini"
        return .init(title: title, generating: status == .running, waiting: status == .waiting, button: button)
    }

    private func updateDesktopSessions(_ wins: [ClaudeService.DesktopWindowState]) {
        var seen = Set<String>()
        func record(name rawName: String, generating: Bool, waiting: Bool, window: AXUIElement, button: AXUIElement?) {
            let name = (rawName.isEmpty || rawName == "Gemini") ? "Gemini" : rawName
            let id = "gemini-desktop:" + name
            seen.insert(id)
            let existing = desktopSessions.first { $0.id == id }
            guard generating || waiting || existing != nil else { return }
            var s = existing ?? DesktopSession(id: id, name: name, state: .running)
            var newState: DesktopSession.State = waiting ? .waiting : (generating ? .running : .done)
            if newState == .done && s.state == .running && current?.source == .desktop {
                newState = .running
            }
            if s.state == .done && newState != .done { s.startedAt = Date() }
            if newState != s.state || s.window == nil {
                s.state = newState
                s.activity = newState == .waiting ? tr("Wartet auf deine Antwort") : (newState == .running ? tr("Schreibt eine Antwort …") : tr("Fertig"))
                s.updatedAt = Date()
            }
            s.window = window
            if let button { s.chatButton = button }
            if let i = desktopSessions.firstIndex(where: { $0.id == s.id }) {
                if desktopSessions[i] != s || desktopSessions[i].window == nil { desktopSessions[i] = s }
            } else {
                desktopSessions.append(s)
            }
        }

        for w in wins {
            for chat in w.sidebarChats {
                record(name: chat.title, generating: chat.generating, waiting: chat.waiting, window: w.window, button: chat.button)
            }
            let mainTitle = (w.title.isEmpty || w.title == "Gemini") ? "Gemini" : w.title
            let alreadyInSidebar = w.sidebarChats.contains { $0.title.caseInsensitiveCompare(mainTitle) == .orderedSame }
            if !alreadyInSidebar && (w.mainGenerating || w.waiting || w.sidebarChats.isEmpty) {
                let effectiveGenerating = w.sidebarChats.isEmpty ? w.generating : w.mainGenerating
                record(name: mainTitle, generating: effectiveGenerating, waiting: w.waiting && w.sidebarChats.isEmpty, window: w.window, button: nil)
            }
        }
        let inGrace = current?.source == .desktop
        for i in desktopSessions.indices where !seen.contains(desktopSessions[i].id) && desktopSessions[i].state != .done {
            if inGrace && desktopSessions[i].state == .running { continue }
            desktopSessions[i].state = .done
            desktopSessions[i].activity = tr("Fertig")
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
        if let btn = s.chatButton {
            _ = AXUIElementPerformAction(btn, kAXPressAction as CFString)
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

            let escapedExe = exe.path.replacingOccurrences(of: " ", with: "\\ ")
            if let raw = try? String(contentsOf: GeminiPaths.antigravityHooks, encoding: .utf8),
               raw.contains("notch-mcp"), (!raw.contains("antigravity-question") || !raw.contains(escapedExe)) {
                _ = GeminiService.connectAntigravity()
            }
            if let raw = try? String(contentsOf: GeminiPaths.geminiCLISettings, encoding: .utf8),
               raw.contains("notch-mcp"), (!raw.contains("gemini-cli-permission") || !raw.contains(escapedExe)) {
                _ = GeminiService.connectGeminiCLI()
            }
        }
    }
}
