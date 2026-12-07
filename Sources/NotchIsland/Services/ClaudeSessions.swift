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

    static func == (a: DesktopSession, b: DesktopSession) -> Bool {
        a.id == b.id && a.state == b.state && a.activity == b.activity && a.name == b.name && a.updatedAt == b.updatedAt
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

    var activeSessionCount: Int { desktopSessions.filter { $0.state != .done }.count }

    // MARK: Claude Desktop (Fenster)

    struct DesktopChatState {
        let title: String
        let generating: Bool
        let waiting: Bool
        let button: AXUIElement?
    }

    struct DesktopWindowState {
        let window: AXUIElement
        let title: String
        let generating: Bool
        let waiting: Bool
        var mainGenerating: Bool = false
        var sidebarChats: [DesktopChatState] = []
    }

    func updateDesktopSessions(_ wins: [DesktopWindowState]) {
        var seen = Set<String>()
        func record(name rawName: String, generating: Bool, waiting: Bool, window: AXUIElement, button: AXUIElement?) {
            let name = (rawName.isEmpty || rawName == "Claude") ? "Claude" : rawName
            let id = "desktop:" + name
            seen.insert(id)
            let existing = desktopSessions.first { $0.id == id }
            guard generating || waiting || existing != nil else { return }
            var s = existing ?? DesktopSession(id: id, name: name, state: .running)
            var newState: DesktopSession.State = waiting ? .waiting : (generating ? .running : .done)
            // Kurze Pausen zwischen zwei Werkzeugschritten (5-Sekunden-Schonfrist von `current`) nicht als „fertig“ werten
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
            upsert(s)
        }

        for w in wins {
            for chat in w.sidebarChats {
                record(name: chat.title, generating: chat.generating, waiting: chat.waiting, window: w.window, button: chat.button)
            }
            let mainTitle = (w.title.isEmpty || w.title == "Claude") ? "Claude" : w.title
            let alreadyInSidebar = w.sidebarChats.contains { $0.title.caseInsensitiveCompare(mainTitle) == .orderedSame }
            if !alreadyInSidebar && (w.mainGenerating || w.waiting || w.sidebarChats.isEmpty) {
                let effectiveGenerating = w.sidebarChats.isEmpty ? w.generating : w.mainGenerating
                record(name: mainTitle, generating: effectiveGenerating, waiting: w.waiting && w.sidebarChats.isEmpty, window: w.window, button: nil)
            }
        }
        // Fenster geschlossen oder Chat nicht mehr in der Seitenleiste aktiv → nach der 5s-Schonfrist als fertig markieren
        let inGrace = current?.source == .desktop
        for i in desktopSessions.indices where !seen.contains(desktopSessions[i].id) && desktopSessions[i].state != .done {
            if inGrace && desktopSessions[i].state == .running { continue }
            desktopSessions[i].state = .done
            desktopSessions[i].activity = tr("Fertig")
            desktopSessions[i].updatedAt = Date()
        }
    }

    private func upsert(_ s: DesktopSession) {
        if let i = desktopSessions.firstIndex(where: { $0.id == s.id }) {
            if desktopSessions[i] != s || desktopSessions[i].window == nil { desktopSessions[i] = s }
        } else {
            desktopSessions.append(s)
        }
        // alte, fertige Sitzungen aufräumen
        let now = Date()
        desktopSessions.removeAll { $0.state == .done && now.timeIntervalSince($0.updatedAt) > 1800 }
    }

    /// Zur Sitzung springen: Claude-Fenster nach vorn holen und ggf. den laufenden Hintergrund-Chat öffnen
    func focus(_ s: DesktopSession) {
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

// MARK: - Übersicht im Claude-Tab

struct DesktopSessionsView: View {
    @ObservedObject var claude = ClaudeService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionLabel(text: tr("Sitzungen"))
                Spacer()
                let n = claude.activeSessionCount
                if n > 0 {
                    Text(tr("\(n) aktiv")).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.claude)
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 5) {
                    ForEach(claude.visibleSessions) { s in
                        DesktopSessionRow(session: s)
                            .onTapGesture { claude.focus(s) }
                    }
                }
            }
        }
    }
}

struct DesktopSessionRow: View {
    let session: DesktopSession
    var accent: Color = .claude

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(color.opacity(0.18))
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(color)
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Text(session.name).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 2)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(session.state == .done ? stateText : formatDuration(ctx.date.timeIntervalSince(session.startedAt)))
                            .font(.system(size: 9.5, weight: .semibold).monospacedDigit()).foregroundStyle(color)
                    }
                }
                Text(session.activity ?? stateText)
                    .font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.55)).lineLimit(1)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(session.state == .waiting ? Color.yellow.opacity(0.12) : Color.white.opacity(0.05)))
        .contentShape(Rectangle())
        .help(tr("Klicken, um zu dieser Sitzung zu springen"))
    }

    private var color: Color {
        switch session.state {
        case .waiting: return .yellow
        case .running: return accent
        case .done: return .green
        }
    }

    private var stateText: String {
        switch session.state {
        case .waiting: return tr("wartet")
        case .running: return tr("läuft")
        case .done: return tr("fertig")
        }
    }
}
