import AppKit
import ApplicationServices

/// Eine Anfrage, von der die Insel weiß, deren Inhalt sie aber (noch) nicht lesen kann:
/// Der Chat ist nicht geöffnet, das Claude-Fenster ist zu, oder ein Terminal wartet auf etwas ohne Hook (z. B. Plan-Freigabe).
struct WaitingRequest: Equatable {
    enum Origin { case chat, note, code }
    let origin: Origin
    /// Name des Chats bzw. der Session
    let title: String
    /// Was Claude selbst dazu sagt („Claude benötigt deine Erlaubnis“)
    var reason = ""
    var sessionId: String? = nil
    var since = Date()
    /// Der Chat ist im Fenster offen, seine Anfrage aber nicht lesbar
    var isOpen = false
    var button: AXUIElement? = nil
    var window: AXUIElement? = nil

    var key: String {
        switch origin {
        case .code: return "wait|code|" + (sessionId ?? title)
        case .chat, .note: return "wait|chat|" + title.lowercased()
        }
    }

    static func == (a: WaitingRequest, b: WaitingRequest) -> Bool {
        a.key == b.key && a.reason == b.reason && a.isOpen == b.isOpen
    }
}

/// Sammelt wartende Chats aus Seitenleiste, Mitteilungen und Claude-Code-Sessions zu einer Liste ohne Doppelte.
struct WaitingTracker {
    /// Offener Chat ohne lesbare Anfrage: erst melden, wenn das so bleibt (die Karte braucht einen Moment)
    static let openGrace: TimeInterval = 3
    static let noteLifetime: TimeInterval = 1800

    var chats: [WaitingRequest] = []
    var notes: [WaitingRequest] = []
    var code: [WaitingRequest] = []
    /// Mit „Später“ weggelegt – bis der Chat nicht mehr wartet
    private(set) var snoozed: Set<String> = []
    private var handedBack: [String: Date] = [:]
    private var answered: (title: String, at: Date)?

    static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// Ergebnis eines Durchlaufs durch die Claude-Fenster übernehmen.
    mutating func scanned(_ windows: [ClaudeService.DesktopWindowState], complete: Bool, claudeInFront: Bool, now: Date = Date()) {
        var found: [WaitingRequest] = []
        var settled: [String] = []   // Chats, deren Lage im Fenster selbst zu sehen ist
        for w in windows {
            for c in w.sidebarChats {
                let open = Self.same(w.title, c.title)
                // Steht die Anfrage lesbar im Fenster oder hat man den Chat gerade vor sich, braucht es keinen Platzhalter
                if !c.waiting || (open && (w.hasPrompt || claudeInFront)) { settled.append(c.title); continue }
                if found.contains(where: { Self.same($0.title, c.title) }) { continue }
                let since = chats.first { Self.same($0.title, c.title) }?.since ?? now
                found.append(WaitingRequest(origin: .chat, title: c.title, since: since, isOpen: open, button: c.button, window: w.window))
            }
        }
        // Abgebrochener oder leerer Durchlauf beweist nicht, dass eine Anfrage erledigt ist
        if !complete {
            found += chats.filter { old in
                !found.contains { Self.same($0.title, old.title) } && !settled.contains { Self.same($0, old.title) }
            }
        }
        chats = found
        notes.removeAll { n in
            (claudeInFront && (n.title == "Claude" || windows.contains { Self.same($0.title, n.title) }))
                || now.timeIntervalSince(n.since) > Self.noteLifetime
                || settled.contains { Self.same($0, n.title) } || found.contains { Self.same($0.title, n.title) }
        }
        forgetSnoozed()
    }

    /// Claude hat selbst eine macOS-Mitteilung geschickt („… benötigt deine Eingabe“).
    mutating func noted(title: String, reason: String, now: Date = Date()) {
        notes.removeAll { Self.same($0.title, title) }
        let n = WaitingRequest(origin: .note, title: title, reason: reason, since: now)
        snoozed.remove(n.key)   // neue Mitteilung = neue Anfrage
        notes.append(n)
    }

    mutating func snooze(_ key: String) { snoozed.insert(key) }

    mutating func answered(title: String, now: Date = Date()) {
        answered = (title, now)
        notes.removeAll { Self.same($0.title, title) }
    }

    mutating func clearChats() { chats = []; notes = []; forgetSnoozed() }

    /// Was die Insel zeigen soll. `covered`: Namen der Chats, deren Anfrage schon lesbar vorliegt.
    func visible(covered: [String], now: Date = Date()) -> [WaitingRequest] {
        var out: [WaitingRequest] = []
        for r in chats + notes + code {
            if snoozed.contains(r.key) || covered.contains(where: { Self.same($0, r.title) }) { continue }
            if r.isOpen, now.timeIntervalSince(r.since) < Self.openGrace { continue }
            // Gerade beantwortet: Die Markierung in der Seitenleiste hinkt ein paar Sekunden hinterher
            if let a = answered, now.timeIntervalSince(a.at) < 10, Self.same(a.title, r.title) { continue }
            // Dieselbe Session kann als Chat und als Claude-Code-Eintrag auftauchen
            if out.contains(where: { Self.same($0.title, r.title) }) { continue }
            out.append(r)
        }
        return out
    }

    /// Session, deren Anfrage man bewusst ans Terminal gegeben hat. Gilt, bis dort nichts mehr wartet.
    mutating func snoozeCode(_ sessionId: String, now: Date = Date()) {
        guard !sessionId.isEmpty else { return }
        handedBack[sessionId] = now
    }

    mutating func setCode(_ list: [WaitingRequest], now: Date = Date()) {
        // Eine halbe Minute Luft: So lange kann es dauern, bis das Terminal „wartet“ meldet
        handedBack = handedBack.filter { id, at in now.timeIntervalSince(at) < 30 || list.contains { $0.sessionId == id } }
        for r in list { if let id = r.sessionId, handedBack[id] != nil { snoozed.insert(r.key) } }
        code = list
        forgetSnoozed()
    }

    private mutating func forgetSnoozed() {
        snoozed.formIntersection((chats + notes + code).map(\.key))
    }

    // MARK: Texte aus der Claude-App

    /// Erkennt Claudes Mitteilungen über offene Anfragen. Gibt Chat-Name („“ = unbekannt) und Grund zurück.
    static func parseNote(title: String, body: String) -> (title: String, reason: String)? {
        let phrases = ["deine erlaubnis", "deine eingabe", "deine antwort", "deine zustimmung", "deine genehmigung", "deine freigabe",
                       "your permission", "needs permission", "your input", "your answer", "your approval", "waiting for you"]
        func asks(_ s: String) -> Bool { let l = s.lowercased(); return phrases.contains { l.contains($0) } }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines), b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        // „Claude benötigt deine Erlaubnis“ steht mal im Titel (Text = worum es geht), mal im Text (Titel = Chat)
        if asks(t) { return ("", b.isEmpty ? t : b) }
        guard asks(b), b.count < 160 else { return nil }
        return (same(t, "Claude") ? "" : t, b)
    }
}

extension ClaudeService {
    // MARK: Eingänge

    /// Mitteilung der Claude-App – erreicht die Insel auch, wenn das Fenster geschlossen oder die Seitenleiste eingeklappt ist.
    func receivedNote(title: String, body: String) {
        guard Prefs.on(Prefs.detectClaude), let n = WaitingTracker.parseNote(title: title, body: body) else { return }
        DevBridge.log("Claude-Mitteilung: offene Anfrage")
        waiting.noted(title: n.title.isEmpty ? "Claude" : n.title, reason: n.reason)
        pace.hurry()
        // Kurz warten: Meist steht die Anfrage gleich lesbar im Fenster oder in der Seitenleiste
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refreshPromptQueue() }
    }

    /// Claude-Code-Sessions, die auf etwas warten, das kein Hook in die Insel bringt (Plan-Freigabe, ans Terminal zurückgegeben …).
    func updateCodeWaiting(_ sessions: [ClaudeSession], now: Date = Date()) {
        let list = Self.codeRequests(sessions, pending: pendingSessions, now: now)
        guard list != waiting.code else { return }
        waiting.setCode(list)
        refreshPromptQueue()
    }

    static func codeRequests(_ sessions: [ClaudeSession], pending: Set<String>, now: Date = Date()) -> [WaitingRequest] {
        sessions.filter { $0.status == .blocked && $0.needsAnswer == true && !pending.contains($0.sessionId) && now.timeIntervalSince($0.updatedAt) > 2.5 }
            .map { WaitingRequest(origin: .code, title: $0.displayName, reason: $0.message ?? "", sessionId: $0.sessionId, since: $0.updatedAt) }
    }

    // MARK: Darstellung

    func waitingPrompts(covered: [String]) -> [PermissionScanner.Found] {
        waiting.visible(covered: covered).map { r in
            let loading = fetching.map { $0.key == r.key } ?? false
            return PermissionScanner.Found(prompt: Self.prompt(for: r, loading: loading), elements: [], window: r.window)
        }
    }

    static func prompt(for r: WaitingRequest, loading: Bool = false) -> PermissionPrompt {
        let detail: String
        var options: [PermissionPrompt.Option] = [.init(id: 0, label: tr("Später"), role: .other)]
        switch r.origin {
        case .chat where !r.isOpen:
            detail = loading ? tr("Anfrage wird geholt …") : tr("Der Chat ist gerade nicht geöffnet")
            options.append(.init(id: 1, label: tr("Anfrage anzeigen"), role: .allow))
        case .chat, .note:
            detail = tr("Antworten geht direkt im Chat")
            options.append(.init(id: 1, label: tr("Zum Chat"), role: .allow))
        case .code:
            detail = tr("Antworten geht direkt in der Session")
            options.append(.init(id: 1, label: tr("Zur Session"), role: .allow))
        }
        return PermissionPrompt(key: r.key, title: r.reason.isEmpty ? tr("Eine Anfrage wartet auf deine Antwort") : String(r.reason.prefix(140)),
                                detail: detail, options: loading ? [] : options, sessionId: r.sessionId,
                                source: r.title == "Claude" ? "" : r.title, waiting: true)
    }

    // MARK: Antworten

    func respondWaiting(_ p: PermissionPrompt, _ option: PermissionPrompt.Option) {
        haptic()
        guard option.role == .allow else {
            waiting.snooze(p.key)
            permission = nil
            refreshPromptQueue()
            return
        }
        openWaiting(p.key, inIsland: true)
    }

    /// Chat zur Anfrage öffnen. `inIsland`: Claude bleibt im Hintergrund, die Anfrage erscheint mit ihren echten Knöpfen in der Insel.
    func openWaiting(_ key: String, inIsland: Bool) {
        guard let r = (waiting.chats + waiting.notes + waiting.code).first(where: { $0.key == key }) else {
            permission = nil
            refreshPromptQueue()
            return
        }
        if r.origin == .code, let id = r.sessionId {
            waiting.snooze(key)
            permission = nil
            refreshPromptQueue()
            focusTerminal(sessionId: id)
            return
        }
        if inIsland, r.origin == .chat, !r.isOpen, let b = r.button,
           AXUIElementPerformAction(b, kAXPressAction as CFString) == .success {
            DevBridge.log("Wartender Chat im Hintergrund geöffnet")
            fetching = (key, r.title)
            pace.hurry()
            refreshPromptQueue()
            // Kommt nichts Lesbares an, den Chat zeigen statt den Nutzer warten zu lassen
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, self.fetching?.key == key else { return }
                DevBridge.log("Anfrage nicht lesbar – Chat wird gezeigt")
                self.showInClaude(r)
            }
            return
        }
        showInClaude(r)
    }

    private func showInClaude(_ r: WaitingRequest) {
        fetching = nil
        waiting.snooze(r.key)
        if let b = r.button { _ = AXUIElementPerformAction(b, kAXPressAction as CFString) }
        if let w = r.window {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        AppInfo.activate(Const.claudeBundle)   // öffnet auch ein geschlossenes Fenster wieder
        permission = nil
        pace.hurry()
        refreshPromptQueue()
    }
}
