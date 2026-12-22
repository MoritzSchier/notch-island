import AppKit
import SwiftUI
import ApplicationServices

struct ClaudeTask: Identifiable, Equatable {
    enum Source: String { case desktop, mcp, code }
    enum State: String { case running, waiting, done, error }

    struct LogEntry: Equatable, Identifiable {
        let id = UUID()
        let date: Date
        let text: String
    }

    let id = UUID()
    var source: Source
    var title: String
    var detail: String? = nil
    var progress: Double? = nil
    var state: State
    var startedAt = Date()
    var finishedAt: Date? = nil
    var steps: [String] = []
    var currentStep: Int? = nil   // 0-basiert
    var log: [LogEntry] = []

    var elapsed: TimeInterval { (finishedAt ?? Date()).timeIntervalSince(startedAt) }

    /// Fortschritt aus Schritten ableiten, falls Claude keinen Prozentwert schickt.
    var effectiveProgress: Double? {
        if let progress { return progress }
        if !steps.isEmpty, let c = currentStep { return Double(c) / Double(steps.count) }
        return nil
    }

    /// Geschätzte Restzeit (nur bei echtem Fortschritt).
    func remaining(at now: Date = Date()) -> TimeInterval? {
        guard let p = effectiveProgress, p > 0.05, p < 1 else { return nil }
        let e = now.timeIntervalSince(startedAt)
        return e * (1 - p) / p
    }

    /// Aktive Aufgabe? Im Modus „Bei großen Aufgaben“ wird Claude (bzw. Gemini) sofort zum Haupt-Tab, solange gearbeitet wird.
    var isBig: Bool {
        state == .running || state == .waiting
    }
}

enum ClaudePrimaryMode: String, CaseIterable, Identifiable {
    case off, auto, always
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return tr("Aus")
        case .auto: return tr("Bei großen Aufgaben")
        case .always: return tr("Immer")
        }
    }
}

/// Wie oft die Fenster einer App über die Bedienungshilfen gelesen werden: zügig, solange dort gearbeitet wird oder die App
/// vorn ist, sonst selten. Je länger ein Durchlauf dauert (großer Chat), desto größer der Abstand – das hält beide Apps ruhig.
struct ScanPace {
    private(set) var next = Date.distantPast

    static func delay(duration: TimeInterval, busy: Bool) -> TimeInterval {
        busy ? min(4, max(0.9, duration * 2)) : min(10, max(2.5, duration * 8))
    }

    mutating func finished(duration: TimeInterval, busy: Bool, now: Date = Date()) {
        next = now.addingTimeInterval(Self.delay(duration: duration, busy: busy))
    }
    /// Beim nächsten Takt sofort wieder lesen
    mutating func hurry() { next = .distantPast }

    /// `front`: App ist gerade vorn – dann nicht auf einen langen Abstand warten
    func isDue(front: Bool, now: Date = Date()) -> Bool {
        now >= next || (front && next.timeIntervalSince(now) > 3)
    }
}

/// Zeigt, woran Claude gerade arbeitet.
/// Quellen: 1) Claude-Desktop-App (erkennt den „Stopp“-Knopf über die Bedienungshilfen),
///          2) MCP-Werkzeug `notch_status` (Claude meldet selbst Fortschritt),
///          3) Claude-Code-Hooks bzw. URL `notchisland://claude?...`.
final class ClaudeService: ObservableObject {
    static let shared = ClaudeService()

    @Published private(set) var current: ClaudeTask?
    @Published private(set) var history: [ClaudeTask] = []
    @Published private(set) var axTrusted = AXIsProcessTrusted()
    @Published var permission: PermissionPrompt?
    var permissionElements: [AXUIElement] = []
    var answeredKey = ""
    var answeredAt = Date.distantPast
    var answeredLabel = ""
    var retried = false
    var permissionIsDemo = false
    /// Wann zuletzt eine Anfrage in der Insel stand (gegen doppelte „Aufmerksamkeit“-Hinweise)
    var lastPromptAt = Date.distantPast
    /// Anfragen aus Claude-Code-, Antigravity- & Gemini-CLI-Hooks (mehrere Terminals/Agenten möglich)
    var externalPrompts: [PermissionPrompt] = [] {
        didSet {
            let claudeIds = Set(externalPrompts.filter { $0.provider == .claude }.compactMap(\.sessionId).filter { !$0.isEmpty })
            if claudeIds != pendingSessions { pendingSessions = claudeIds }
            let geminiIds = Set(externalPrompts.filter { $0.provider == .gemini }.compactMap(\.sessionId).filter { !$0.isEmpty })
            if geminiIds != pendingGeminiSessions { pendingGeminiSessions = geminiIds }
        }
    }
    /// Offene Hook-Anfragen mit ihrem Zustand (mehrseitige Rückfragen)
    var codeRequests: [String: CodeRequest] = [:]
    /// Claude-Code-Sessions mit offener Anfrage in der Notch → Ampel rot
    @Published var pendingSessions: Set<String> = []
    /// Antigravity- & Gemini-CLI-Sessions mit offener Anfrage in der Notch → Ampel rot
    @Published var pendingGeminiSessions: Set<String> = []
    /// Zuletzt per Bedienungshilfen gefundene Anfragen
    var lastAXPrompts: [PermissionScanner.Found] = []
    /// Wie viele Anfragen gerade offen sind (alle Agenten zusammen)
    @Published var queueCount = 0
    /// Claude-Desktop-Fenster (mehrere Unterhaltungen gleichzeitig) für die Übersicht
    @Published var desktopSessions: [DesktopSession] = []
    var lastButtonLabels: [String] = []

    private let queue = DispatchQueue(label: "notch.claude", qos: .utility)
    private var polling = false
    var pace = ScanPace()
    /// Chats und Sessions, die warten, ohne dass ihre Anfrage lesbar ist
    var waiting = WaitingTracker()
    /// Chat, dessen Anfrage gerade im Hintergrund geholt wird
    var fetching: (key: String, title: String)?
    /// Bekannte Claude-Fenster: macOS listet nur die auf dem aktuellen Schreibtisch auf, gelesen werden können alle (nur auf `queue`)
    private var knownWindows: [AXUIElement] = []
    private var negatives = 0
    private var manualAX: Set<pid_t> = []
    private var timer: Timer?

    var primaryMode: ClaudePrimaryMode {
        get { ClaudePrimaryMode(rawValue: UserDefaults.standard.string(forKey: Prefs.claudePrimary) ?? "auto") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Prefs.claudePrimary); objectWillChange.send() }
    }

    /// Claude ist gerade der Haupt-Tab: Insel öffnet direkt mit Claude, Claude steht in der kompakten Insel vorn.
    var isPrimary: Bool {
        switch primaryMode {
        case .off: return false
        case .always: return true
        case .auto:
            guard let c = current else { return false }
            return c.isBig
        }
    }

    /// Obergrenze pro Scan, damit sehr lange Chats die App nicht ausbremsen
    static let scanLimit = 9000

    static let stopWords = ["stop response", "stop generating", "stop claude", "antwort stoppen", "antwort anhalten",
                            "generierung stoppen", "stoppen", "stopp", "stop"]

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        let trusted = AXIsProcessTrusted()
        if trusted != axTrusted { axTrusted = trusted }
        guard Prefs.on(Prefs.detectClaude), trusted, !polling else { return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Const.claudeBundle).first else {
            if current?.source == .desktop { finish(.done, silent: true) }
            // App beendet: nichts läuft mehr (sonst bliebe die Anzahl laufender Chats für immer stehen)
            if !desktopSessions.isEmpty { desktopSessions = [] }
            waiting.clearChats()
            fetching = nil
            if !permissionIsDemo { lastAXPrompts = []; applyPrompts([]) }
            return
        }
        let front = AppInfo.frontmost == Const.claudeBundle
        guard pace.isDue(front: front) else { return }
        polling = true
        let pid = app.processIdentifier
        queue.async { [weak self] in
            guard let self else { return }
            let began = Date()
            let r = self.detectGenerating(pid: pid)
            let took = Date().timeIntervalSince(began)
            DispatchQueue.main.async {
                self.polling = false
                self.pace.finished(duration: took, busy: front || r.generating || self.current != nil || self.permission != nil || self.fetching != nil)
                // Eine offene Erlaubnis oder Rückfrage zählt als "wartet" – nicht als fertig
                let sidebarActive = r.windows.flatMap(\.sidebarChats)
                let activeTitle: String? = sidebarActive.first(where: { $0.waiting })?.title
                    ?? sidebarActive.first(where: { $0.generating })?.title
                    ?? r.windows.first(where: { $0.mainGenerating || $0.waiting })?.title
                    ?? r.windows.first(where: { $0.generating || $0.waiting })?.title
                let activeCount = max(sidebarActive.count, r.windows.filter { $0.generating || $0.waiting }.count)
                self.applyDetection(r.generating || !r.questions.isEmpty || !r.permissions.isEmpty,
                                    complete: r.complete, visited: r.visited, windowTitle: activeTitle, activeCount: activeCount)
                self.updateDesktopSessions(r.windows, complete: r.complete)
                self.waiting.scanned(r.windows, complete: r.complete, claudeInFront: AppInfo.isVisiblyFrontmost(Const.claudeBundle))
                self.lastAXPrompts = r.permissions + r.questions
                self.applyPrompts(self.lastAXPrompts)
                // („Claude benötigt deine Aufmerksamkeit“ wurde entfernt – zu viele Fehlalarme)
            }
        }
    }

    /// So lange muss der Stopp-Knopf fehlen, bis eine Antwort als fertig gilt. Zwischen zwei Werkzeugschritten
    /// verschwindet er in der Claude-App kurz, das soll noch nicht als „fertig“ zählen.
    static let doneAfter: TimeInterval = 5
    private var missingSince: Date?
    private var incompleteSince: Date?
    static let unreadableTimeout: TimeInterval = 180

    /// Zeigt an, ob `current` eine eigenständige Aufgabe ist (Claude Desktop Chat/Cowork, MCP oder Vorschau),
    /// die nicht bereits als aktive `claude-desktop`-Session im `SessionStore` läuft.
    static func hasStandaloneTask(
        current: ClaudeTask?,
        codeSessions: [ClaudeSession],
        displayStatus: (ClaudeSession) -> SessionStatus,
        desktopSessions: [DesktopSession] = []
    ) -> Bool {
        guard let t = current else { return false }
        if t.source != .desktop || !t.steps.isEmpty { return true }
        let activeDesktopCode = codeSessions.filter { s in
            guard s.entrypoint == "claude-desktop" else { return false }
            let st = displayStatus(s)
            return st == .working || st == .blocked
        }
        if activeDesktopCode.isEmpty { return true }
        // Läuft zusätzlich zu einer aktiven Claude-Code-Session ein normaler Chat (anderer Name), beide anzeigen
        let codeNames = Set(activeDesktopCode.map { $0.displayName.lowercased() })
        let runningDesktop = desktopSessions.filter { $0.state != .done }
        if runningDesktop.contains(where: {
            let n = $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return !n.isEmpty && n != "Claude" && !codeNames.contains(n.lowercased())
        }) {
            return true
        }
        return false
    }

    enum SidebarChatStatus: Equatable {
        case running
        case waiting
    }

    /// Bereinigt Titel aus `AXWebArea` / `AXWindow` (z. B. „Dynamic Island Mac-App - Claude“ → „Dynamic Island Mac-App“).
    static func cleanChatTitle(_ raw: String?) -> String? {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        for suffix in [" - Claude", " — Claude", " – Claude", " | Claude"] {
            if t.hasSuffix(suffix) {
                t = String(t.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        if t.isEmpty || t.caseInsensitiveCompare("Claude") == .orderedSame { return nil }
        return t
    }

    /// Erkennt Status-Badges in der Claude-Desktop-Seitenleiste (`AXApplicationStatus`, z. B. „Läuft“, „Running“, „Wartet“).
    /// Ignoriert ausdrücklich Fertig-/Bereit-Markierungen („Fertig“, „Abgeschlossen“, „Bereit zur Überprüfung“ …).
    static func sidebarStatus(from raw: String) -> SidebarChatStatus? {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !low.isEmpty else { return nil }
        let doneWords = ["fertig", "abgeschlossen", "bereit", "completed", "done", "ready", "finished", "verbunden", "connected"]
        if doneWords.contains(where: { low == $0 || low.hasPrefix($0 + " ") }) { return nil }
        let waitingWords = ["wartet", "warte auf", "waiting", "awaiting", "berechtigung", "permission", "blockiert", "blocked", "benötigt eingabe", "eingabe erforderlich", "benötigt aufmerksamkeit",
                            "needs input", "needs attention", "requires input", "requires approval", "input needed"]
        if waitingWords.contains(where: { low.contains($0) }) { return .waiting }
        let runningWords = ["läuft", "running", "working", "generating", "responding", "streaming",
                            "in progress", "arbeitet", "schreibt", "denkt nach", "thinking"]
        if runningWords.contains(where: { low == $0 || low.contains($0) }) { return .running }
        return nil
    }

    /// Trennt „<Chat-Name> <Status>“. Mit bekanntem Namen zählt nur, was dahinter steht – ein Chat, der „Warte auf Antwort“ heißt, wartet nicht.
    static func splitSidebarLabel(_ raw: String, title: String?) -> (title: String, status: SidebarChatStatus)? {
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty {
            guard label.hasPrefix(title), let st = sidebarStatus(from: String(label.dropFirst(title.count))) else { return nil }
            return (title, st)
        }
        for suffix in ["Läuft", "Running", "Warte auf Antwort", "Wartet", "Berechtigungen erforderlich", "Benötigt Eingabe",
                       "Awaiting response", "Waiting for response", "Waiting", "Needs permissions", "Needs input"] where label.hasSuffix(" " + suffix) {
            guard let st = sidebarStatus(from: suffix) else { continue }
            return (String(label.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines), st)
        }
        return nil
    }

    /// Zusätzliche Streaming-Signale im Hauptbereich (greifen auch, wenn ein Einstellungs-Dialog den Stopp-Knopf verdeckt).
    static func isStreamingIndicator(subrole: String?, description: String?, statusText: String?) -> Bool {
        if subrole == "AXDocumentArticle", let d = description?.lowercased(),
           d.contains("wird gestreamt") || d.contains("streaming") {
            return true
        }
        if subrole == "AXApplicationStatus" {
            let combined = [description, statusText].compactMap { $0 }.joined(separator: " ").lowercased()
            let phrases = ["claude antwortet", "claude is responding", "claude is thinking",
                           "claude is generating", "claude is typing"]
            if phrases.contains(where: { combined.contains($0) }) { return true }
        }
        return false
    }

    private func applyDetection(_ generating: Bool, complete: Bool, visited: Int, windowTitle: String? = nil, activeCount: Int = 1) {
        if generating {
            if let m = missingSince {
                DevBridge.log("Stopp-Knopf/Status wieder da nach \(String(format: "%.1f", Date().timeIntervalSince(m))) s, Antwort läuft weiter")
            }
            negatives = 0
            missingSince = nil
            incompleteSince = nil
            let cleanTitle = Self.cleanChatTitle(windowTitle)
            let multiDetail: String? = activeCount > 1 ? tr("\(activeCount) Chats aktiv") : nil
            if current == nil {
                current = ClaudeTask(source: .desktop, title: cleanTitle ?? tr("Claude denkt nach …"), detail: multiDetail, state: .running)
            } else if current?.source == .desktop {
                if let cleanTitle, current?.title == tr("Claude denkt nach …") || current?.title != cleanTitle {
                    current?.title = cleanTitle
                }
                if current?.detail != multiDetail { current?.detail = multiDetail }
            }
        } else if current?.source == .desktop {
            // Unvollständiger Scan (Zeitlimit, sehr langer Chat) beweist nicht, dass der Knopf weg ist
            guard complete else {
                if incompleteSince == nil { incompleteSince = Date(); DevBridge.log("Claude-App nicht lesbar (\(visited) Elemente), zählt nicht als fertig") }
                // Bleibt die App lange unlesbar (Fenster zu), still beenden statt ewig „arbeitet“
                if Date().timeIntervalSince(incompleteSince ?? Date()) > Self.unreadableTimeout {
                    DevBridge.log("Claude-App seit \(Int(Self.unreadableTimeout)) s nicht lesbar, Aufgabe still beendet")
                    finish(.done, silent: true)
                }
                return
            }
            incompleteSince = nil
            negatives += 1
            if missingSince == nil { missingSince = Date(); DevBridge.log("Stopp-Knopf weg (\(visited) Elemente)") }
            if negatives >= 3, Date().timeIntervalSince(missingSince ?? Date()) >= Self.doneAfter {
                DevBridge.log("Claude fertig nach \(negatives) Scans ohne Stopp-Knopf (\(visited) Elemente)")
                finish(.done)
            }
        }
    }

    /// Durchsucht die Fenster der Claude-App nach einem „Stopp“-Knopf (sichtbar, solange eine Antwort entsteht).
    struct Detection {
        var generating = false
        /// Alle Fenster vollständig durchsucht (kein Zeitlimit, keine Obergrenze erreicht)
        var complete = true
        var visited = 0
        var permissions: [PermissionScanner.Found] = []
        var questions: [PermissionScanner.Found] = []
        var windows: [DesktopWindowState] = []
    }

    /// Durchsucht die Fenster der Claude-App: „Stopp“-Knopf, laufende Hintergrund-Chats in der Seitenleiste,
    /// Streaming-Indikatoren im Hauptbereich, Erlaubnis-Dialoge und Rückfragen.
    private func detectGenerating(pid: pid_t) -> Detection {
        let app = AXUIElementCreateApplication(pid)
        if !manualAX.contains(pid) {
            // Electron-Apps legen ihren Bedienungshilfen-Baum erst offen, wenn man darum bittet.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            manualAX.insert(pid)
        }
        AXUIElementSetMessagingTimeout(app, 0.4)
        var r = Detection()
        guard var windows = AX.attr(app, kAXWindowsAttribute as String) as? [AXUIElement] else { r.complete = false; return r }
        // Fenster auf anderen Schreibtischen oder ausgeblendete fehlen in der Liste, antworten aber weiter
        windows += knownWindows.filter { k in
            !windows.contains { CFEqual($0, k) } && AX.string(k, kAXRoleAttribute as String) == (kAXWindowRole as String)
        }
        knownWindows = windows
        // Kein Fenster offen: Daraus folgt nicht, dass Claude fertig ist
        if windows.isEmpty { r.complete = false }
        var visited = 0
        var labels: [String] = []
        for win in windows {
            // Natürliche DOM-Reihenfolge (children.reversed() auf LIFO-Stack), damit die Seitenleiste immer vor sehr langen Chats gescannt wird
            var stack: [(el: AXUIElement, inSidebar: Bool)] = [(win, false)]
            var permCandidates: [AXUIElement] = []
            let questionsBefore = r.questions.count
            var winMainGenerating = false
            var winSidebarChats: [DesktopChatState] = []
            var webAreaTitle: String?
            while let item = stack.popLast() {
                guard visited < Self.scanLimit else { r.complete = false; break }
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
                if role == (kAXGroupRole as String) {
                    let subrole = AX.string(el, kAXSubroleAttribute as String)
                    if !inSidebar {
                        if subrole == "AXLandmarkComplementary" {
                            inSidebar = true
                        } else if let dom = AX.attr(el, "AXDOMClassList") as? [String],
                                  dom.contains(where: { $0.contains("dframe-sidebar") }) {
                            inSidebar = true
                        }
                    }
                    if !inSidebar {
                        if QuestionScanner.isCard(el) {
                            if let q = QuestionScanner.parse(el) {
                                if !r.questions.contains(where: { $0.prompt.key == q.prompt.key }) { r.questions.append(q) }
                            }
                            continue
                        }
                        if !winMainGenerating {
                            let desc = AX.string(el, kAXDescriptionAttribute as String)
                            let statusText: String? = (subrole == "AXApplicationStatus")
                                ? AX.children(el).compactMap { AX.string($0, kAXValueAttribute as String) }.first
                                : nil
                            if Self.isStreamingIndicator(subrole: subrole, description: desc, statusText: statusText) {
                                winMainGenerating = true
                                r.generating = true
                            }
                        }
                    }
                    stack.append(contentsOf: AX.children(el).reversed().map { ($0, inSidebar) })
                    continue
                }
                // Chats in der Seitenleiste sind Links („<Titel> Läuft“), Projekte/Bereiche Buttons
                if inSidebar && role == "AXLink" {
                    if let chat = Self.inspectSidebarChatButton(el) {
                        if !Self.contains(winSidebarChats, chat) { winSidebarChats.append(chat) }
                        if chat.generating || chat.waiting { r.generating = true }
                    }
                    continue
                }
                if role == (kAXButtonRole as String) {
                    if inSidebar {
                        if let chat = Self.inspectSidebarChatButton(el) {
                            if !Self.contains(winSidebarChats, chat) { winSidebarChats.append(chat) }
                            if chat.generating || chat.waiting { r.generating = true }
                        }
                        continue
                    }
                    let short = PermissionScanner.label(of: el)
                    let label = [AX.string(el, kAXDescriptionAttribute as String),
                                 AX.string(el, kAXTitleAttribute as String),
                                 AX.string(el, kAXHelpAttribute as String)]
                        .compactMap { $0 }.joined(separator: " ").lowercased()
                    if !short.isEmpty && labels.count < 300 { labels.append(short) }
                    if !winMainGenerating, !label.isEmpty, Self.stopWords.contains(where: { label.contains($0) }),
                       !label.contains("aufnahme"), !label.contains("recording"), !label.contains("diktat") {
                        winMainGenerating = true
                        r.generating = true
                    }
                    if PermissionScanner.role(for: short) != nil { permCandidates.append(el) }
                    continue
                }
                stack.append(contentsOf: AX.children(el).reversed().map { ($0, inSidebar) })
            }
            var perms = permCandidates.isEmpty ? [] : PermissionScanner.buildAll(from: permCandidates)
            let winTitle = webAreaTitle ?? Self.cleanChatTitle(AX.string(win, kAXTitleAttribute as String)) ?? ""
            for i in perms.indices { perms[i].window = win; perms[i].prompt.source = winTitle }
            for i in r.questions.indices where r.questions[i].window == nil { r.questions[i].window = win; r.questions[i].prompt.source = winTitle }
            r.permissions += perms
            let winGenerating = winMainGenerating || winSidebarChats.contains(where: { $0.generating })
            let winWaiting = !perms.isEmpty || r.questions.count > questionsBefore || winSidebarChats.contains(where: { $0.waiting })
            r.windows.append(DesktopWindowState(window: win, title: winTitle,
                                                generating: winGenerating,
                                                waiting: winWaiting,
                                                mainGenerating: winMainGenerating,
                                                hasPrompt: !perms.isEmpty || r.questions.count > questionsBefore,
                                                sidebarChats: winSidebarChats))
        }
        r.visited = visited
        // Kein Element lesbar trotz offener Fenster: Die Claude-App liefert zwischen Arbeitsschritten manchmal eine leere Liste
        if !windows.isEmpty && visited == 0 { r.complete = false }
        DispatchQueue.main.async { self.lastButtonLabels = labels }
        return r
    }

    /// Prüft einen Chat-Eintrag in der Claude-Seitenleiste (`AXButton`), ob er ein `AXApplicationStatus`-Kind
    /// („Läuft“, „Running“, „Wartet“ …) trägt – funktioniert auch, wenn im Hauptbereich ein anderer Chat geöffnet ist.
    private static func inspectSidebarChatButton(_ button: AXUIElement) -> DesktopChatState? {
        var foundStatus: SidebarChatStatus?
        var foundTitle: String?
        var stack: [(el: AXUIElement, inStatus: Bool)] = AX.children(button).reversed().map { ($0, false) }
        var seen = 0
        while let cur = stack.popLast(), seen < 16 {
            seen += 1
            let role = AX.string(cur.el, kAXRoleAttribute as String)
            let subrole = AX.string(cur.el, kAXSubroleAttribute as String)
            let isStatus = cur.inStatus || subrole == "AXApplicationStatus"
            if subrole == "AXApplicationStatus" {
                let d = AX.string(cur.el, kAXDescriptionAttribute as String) ?? ""
                if let st = sidebarStatus(from: d) { foundStatus = st }
            }
            if role == (kAXStaticTextRole as String),
               let v = AX.string(cur.el, kAXValueAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !v.isEmpty {
                if isStatus {
                    if foundStatus == nil, let st = sidebarStatus(from: v) { foundStatus = st }
                } else if foundTitle == nil {
                    foundTitle = v
                }
            }
            stack.append(contentsOf: AX.children(cur.el).reversed().map { ($0, isStatus) })
        }
        // Neuere Claude-Versionen hängen den Status nur an die Beschriftung („Dynamic Island Mac-App Läuft“)
        if foundStatus == nil,
           let raw = AX.string(button, kAXTitleAttribute as String) ?? AX.string(button, kAXDescriptionAttribute as String),
           let hit = splitSidebarLabel(raw, title: foundTitle) {
            foundStatus = hit.status
            foundTitle = hit.title
        }
        guard let status = foundStatus else { return nil }
        let title = cleanChatTitle(foundTitle)
            ?? cleanChatTitle(AX.string(button, kAXTitleAttribute as String))
            ?? "Claude"
        return DesktopChatState(title: title, generating: status == .running, waiting: status == .waiting, button: button,
                                url: (AX.attr(button, kAXURLAttribute as String) as? URL)?.absoluteString)
    }

    /// Derselbe Chat steht oft zweimal in der Seitenleiste (angepinnt und unter „Letzte“) – zwei gleichnamige Chats sind trotzdem zwei.
    static func contains(_ list: [DesktopChatState], _ chat: DesktopChatState) -> Bool {
        list.contains { $0.url != nil && chat.url != nil ? $0.url == chat.url : $0.title == chat.title }
    }

    /// Fenster & App der zuletzt gezeigten Anfrage (für „Zum Chat“ und den Mausklick-Ersatz)
    var attentionWindow: AXUIElement?
    var attentionBundleID: String = Const.claudeBundle

    /// Holt genau das App-Fenster nach vorn, in dem die Anfrage steht.
    func focusChat() {
        if let w = attentionWindow {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        AppInfo.activate(attentionBundleID)
    }

    func finish(_ state: ClaudeTask.State, silent: Bool = false, title: String? = nil) {
        guard var t = current else { return }
        t.state = state
        if !t.steps.isEmpty { t.currentStep = state == .done ? t.steps.count : t.currentStep }
        if state == .done { t.progress = 1 }
        t.finishedAt = Date()
        if let title { t.title = title }
        if t.source == .desktop, t.title == tr("Claude denkt nach …") { t.title = tr("Antwort fertig") }
        current = nil
        negatives = 0
        missingSince = nil
        incompleteSince = nil
        history.insert(t, at: 0)
        if history.count > 12 { history.removeLast(history.count - 12) }
        guard !silent else { return }

        let elapsed = formatDuration((t.finishedAt ?? Date()).timeIntervalSince(t.startedAt))
        let front = AppInfo.frontmost == Const.claudeBundle
        let target = t.source == .code ? (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? Const.claudeBundle) : Const.claudeBundle
        let failed = state == .error
        if !front && !failed && Opt.on(Opt.claudeSound) { NSSound(named: "Tink")?.play() }
        // Aktuelles Nutzungslimit gleich mit anzeigen (kurz neu laden, höchstens ~3 s warten)
        ClaudeUsage.shared.refresh {
            let usage = ClaudeUsage.shared.state == .ok ? ClaudeUsage.shared.windows : []
            var sub = t.source == .desktop ? tr("Claude ist fertig") + " · " + elapsed : (t.detail ?? tr("Fertig · \(elapsed)"))
            if let s = ClaudeUsage.shared.session { sub += tr(" · Limit \(Int(s.utilization.rounded())) %") }
            IslandModel.shared.show(Toast(
                symbol: failed ? "exclamationmark.triangle.fill" : "sparkle",
                tint: failed ? .red : .claude,
                title: failed ? tr("Claude: Problem aufgetreten") : t.title,
                subtitle: sub,
                trailing: failed ? .none : (usage.isEmpty ? .check : .usage(usage)),
                duration: front ? 3.5 : 7,
                onTap: { AppInfo.activate(target) }
            ))
        }
    }

    // MARK: Externe Meldungen (MCP, Hooks, URL)

    func handleExternal(_ d: [String: Any]) {
        let kind = d["kind"] as? String ?? "claude"
        switch kind {
        case "gemini":
            GeminiService.shared.handleExternal(d)
            return
        case "permission":
            // Inhalt liegt in einer privaten Datei – über die systemweite Nachricht kommt nur die Kennung
            if let id = d["id"] as? String { addCodeRequest(id: id, kind: .permission) }
        case "question":
            if let id = d["id"] as? String { addCodeRequest(id: id, kind: .question) }
        case "permission_cancel":
            if let id = d["id"] as? String { dropExternal(id) }
        case "toast":
            let isGemini = (d["provider"] as? String)?.lowercased() == "gemini"
            let defaultIcon = isGemini ? "sparkles" : "sparkle"
            IslandModel.shared.show(Toast(symbol: d["icon"] as? String ?? defaultIcon,
                                          tint: isGemini ? .gemini : .claude,
                                          title: d["title"] as? String ?? tr("Hinweis"),
                                          subtitle: d["subtitle"] as? String, duration: 5))
        case "timer":
            if let m = Self.number(d["minutes"]) {
                TimerService.shared.start(seconds: m * 60, label: d["label"] as? String)
            }
        default:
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
                    current = ClaudeTask(source: src, title: title ?? (src == .code ? tr("Claude Code") : tr("Claude arbeitet …")),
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
                // Wird Claude gerade zum Haupt-Tab und die Insel ist offen → dorthin wechseln
                if !wasPrimary && isPrimary && IslandModel.shared.isExpanded {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { IslandModel.shared.tab = .claude }
                }
                if state == .waiting {
                    IslandModel.shared.show(Toast(symbol: "hand.raised.fill", tint: .yellow, title: tr("Claude wartet auf dich"),
                                                  subtitle: detail ?? title, duration: 6,
                                                  onTap: { AppInfo.activate(Const.claudeBundle) }))
                }
            case .done, .error:
                if current == nil {
                    current = ClaudeTask(source: src, title: title ?? tr("Claude"), detail: detail, state: .running)
                }
                if let detail { current?.detail = detail }
                finish(state, title: title)
            }
        }
    }

    func handle(url: URL) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        var d: [String: Any] = [:]
        for q in c.queryItems ?? [] { d[q.name] = q.value ?? "" }
        // Links kann jede Webseite auslösen: Anfragen (Freigaben, Rückfragen) kommen nur über den eigenen Helfer
        d["kind"] = nil
        d["id"] = nil
        let host = (c.host ?? "claude").lowercased()
        if host == "toast" || host == "timer" || host == "gemini" { d["kind"] = host }
        if d["source"] == nil { d["source"] = "code" }
        handleExternal(d)
    }

    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.replacingOccurrences(of: ",", with: ".")) }
        return nil
    }

    static func relative(_ d: Date, now: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Loc.locale
        f.unitsStyle = .full
        return tr("Fertig ") + f.localizedString(for: d, relativeTo: now)
    }

    /// Kleine Vorschau zum Ausprobieren in den Einstellungen.
    func demo() {
        let steps = [tr("Quellen suchen"), tr("12 Quellen lesen"), tr("Zusammenfassen"), tr("Bericht schreiben")]
        handleExternal(["state": "running", "title": "Recherche-Bericht", "detail": "Suche nach Quellen …", "steps": steps, "step": 1])
        for (i, step) in [tr("Lese Quelle 4 von 12 …"), tr("Fasse Kernaussagen zusammen …"), tr("Schreibe Bericht (3 Seiten) …")].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i + 1) * 2.5) {
                self.handleExternal(["state": "running", "detail": step, "step": i + 2])
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 11) {
            self.handleExternal(["state": "done", "title": "Bericht fertig", "detail": "3 Seiten · 12 Quellen"])
        }
    }
}
