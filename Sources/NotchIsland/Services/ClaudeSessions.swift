import AppKit
import SwiftUI
import ApplicationServices

/// Ein Claude-Desktop-Fenster mit laufender oder kürzlich fertiger Antwort.
/// Claude-Code-Sitzungen laufen separat über `SessionStore` (Ampel, Freigaben, Rückfragen).
struct DesktopSession: Identifiable, Equatable {
    enum State: Int { case waiting = 0, running = 1, done = 2 }

    let id: String
    var name: String
    var state: State
    var activity: String?
    var startedAt = Date()
    var updatedAt = Date()
    var window: AXUIElement?
    /// Optionaler Seitenleisten-Eintrag (springt bei Klick direkt zum laufenden Hintergrund-Chat)
    var chatButton: AXUIElement? = nil
    /// Seit wann der Chat nicht mehr als „läuft“ zu sehen ist (kurze Pausen zwischen Werkzeugschritten zählen nicht als fertig)
    var missingSince: Date? = nil
    /// Adresse des Chats – unterscheidet zwei Chats mit gleichem Namen
    var url: String? = nil
    /// Fertige Antwort schon angesehen
    var seen = false

    /// Wie bei Claude Code: fertig bleibt 5 Minuten grün, danach (oder nach dem Ansehen) ruht der Eintrag
    func isResting(now: Date = Date()) -> Bool { state == .done && (seen || now.timeIntervalSince(updatedAt) > 300) }

    static func == (a: DesktopSession, b: DesktopSession) -> Bool {
        a.id == b.id && a.state == b.state && a.activity == b.activity && a.name == b.name && a.updatedAt == b.updatedAt && a.seen == b.seen
    }
}

extension ClaudeService {
    /// Sitzungen für die Übersicht: wartende zuerst, dann laufende, dann kürzlich fertige
    var visibleSessions: [DesktopSession] {
        let now = Date()
        return desktopSessions
            .filter { $0.state != .done || now.timeIntervalSince($0.updatedAt) < 600 }
            .sorted { ($0.state.rawValue, -$0.updatedAt.timeIntervalSince1970) < ($1.state.rawValue, -$1.updatedAt.timeIntervalSince1970) }
    }

    /// Nur App-Chats. Was die Insel anzeigt, zählt `ClaudeTabView.activeStatuses` (App-Chats und Claude Code zusammen).
    var activeSessionCount: Int { desktopSessions.filter { $0.state != .done }.count }

    // MARK: Claude Desktop (Fenster)

    struct DesktopChatState {
        let title: String
        let generating: Bool
        let waiting: Bool
        let button: AXUIElement?
        var url: String? = nil
    }

    struct DesktopWindowState {
        let window: AXUIElement
        let title: String
        let generating: Bool
        let waiting: Bool
        var mainGenerating: Bool = false
        /// Im Fenster steht eine lesbare Erlaubnis oder Rückfrage
        var hasPrompt: Bool = false
        var sidebarChats: [DesktopChatState] = []
    }

    /// Gleicht die Übersicht mit dem letzten Scan ab. Jeder Chat hat seine eigene Schonfrist – fertige Chats gelten also
    /// auch dann als fertig, wenn nebenan noch andere laufen. Gibt die gerade fertig gewordenen Chats zurück.
    @discardableResult
    static func mergeSessions(_ list: inout [DesktopSession], windows: [DesktopWindowState], app: String, prefix: String,
                              complete: Bool, now: Date = Date()) -> [DesktopSession] {
        var active = Set<String>()
        func record(_ rawName: String, waiting: Bool, window: AXUIElement, button: AXUIElement?, url: String? = nil) {
            let name = rawName.isEmpty ? app : rawName
            // Derselbe Chat? Die Adresse entscheidet; ohne Adresse (Hauptfenster) der Name
            let known = list.first { url != nil && $0.url == url } ?? list.first { $0.name == name && ($0.url == nil || url == nil) }
            let base = prefix + name
            let id = known?.id ?? (list.contains { $0.id == base } ? base + "#" + (url ?? "") : base)
            // Derselbe Chat in zwei Fenstern: „wartet“ gewinnt
            if active.contains(id), !waiting { return }
            active.insert(id)
            let state: DesktopSession.State = waiting ? .waiting : .running
            var s = known ?? DesktopSession(id: id, name: name, state: state, startedAt: now, updatedAt: now)
            if s.state == .done { s.startedAt = now }
            s.seen = false
            s.name = name
            if let url { s.url = url }
            if s.state != state { s.state = state; s.updatedAt = now }
            s.activity = waiting ? tr("Wartet auf deine Antwort") : tr("Schreibt eine Antwort …")
            s.window = window
            s.missingSince = nil
            if let button { s.chatButton = button }
            if let i = list.firstIndex(where: { $0.id == id }) { list[i] = s } else { list.append(s) }
        }
        for w in windows {
            for chat in w.sidebarChats where chat.generating || chat.waiting {
                record(chat.title, waiting: chat.waiting, window: w.window, button: chat.button, url: chat.url)
            }
            let inSidebar = w.sidebarChats.contains { $0.title.caseInsensitiveCompare(w.title) == .orderedSame }
            let running = w.sidebarChats.isEmpty ? w.generating : w.mainGenerating
            let waiting = w.waiting && w.sidebarChats.isEmpty
            if !inSidebar, running || waiting { record(w.title, waiting: waiting, window: w.window, button: nil) }
        }
        var finished: [DesktopSession] = []
        if complete {   // ein abgebrochener Scan beweist nicht, dass ein Chat fertig ist
            for i in list.indices where list[i].state != .done && !active.contains(list[i].id) {
                let since = list[i].missingSince ?? now
                list[i].missingSince = since
                guard now.timeIntervalSince(since) >= doneAfter else { continue }
                list[i].state = .done
                list[i].activity = tr("Fertig")
                list[i].updatedAt = since
                finished.append(list[i])
            }
        }
        list.removeAll { $0.state == .done && now.timeIntervalSince($0.updatedAt) > 1800 }
        return finished
    }

    /// Fertige Chats als angesehen markieren (alle oder einen)
    func markSeen(_ id: String? = nil) {
        for i in desktopSessions.indices where desktopSessions[i].state == .done && !desktopSessions[i].seen && (id == nil || desktopSessions[i].id == id) {
            desktopSessions[i].seen = true
        }
    }

    func updateDesktopSessions(_ wins: [DesktopWindowState], complete: Bool) {
        var list = desktopSessions
        let finished = Self.mergeSessions(&list, windows: wins, app: "Claude", prefix: "desktop:", complete: complete)
        if list != desktopSessions || zip(list, desktopSessions).contains(where: { $0.missingSince != $1.missingSince }) { desktopSessions = list }
        // Der letzte laufende Chat meldet sich über `finish` – hier nur die, neben denen noch andere laufen
        if activeSessionCount > 0 { finished.forEach { announce($0, tint: .claude, symbol: "sparkle", app: tr("Claude")) { self.focus($0) } } }
    }

    func announce(_ s: DesktopSession, tint: Color, symbol: String, app: String, open: @escaping (DesktopSession) -> Void) {
        let dur = formatDuration(s.updatedAt.timeIntervalSince(s.startedAt))
        IslandModel.shared.show(Toast(symbol: symbol, tint: tint, title: s.name, subtitle: tr("\(app) ist fertig · \(dur)"),
                                      trailing: .check, duration: 5, onTap: { open(s) }))
    }

    /// Zur Sitzung springen: Claude-Fenster nach vorn holen und ggf. den laufenden Hintergrund-Chat öffnen
    func focus(_ s: DesktopSession) {
        markSeen(s.id)
        if let w = s.window {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        if let btn = s.chatButton {
            _ = AXUIElementPerformAction(btn, kAXPressAction as CFString)
        }
        AppInfo.activate(Const.claudeBundle)
    }
}
