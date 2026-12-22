import SwiftUI
import AppKit

/// Claude-Tab: oben (falls vorhanden) die Aufgabe mit Zwischenständen, darunter alle Sitzungen in einer Liste –
/// Desktop-Chats und Claude Code zusammen, jede genau einmal –, unten das Nutzungslimit.
struct ClaudeTabView: View {
    @ObservedObject var claude = ClaudeService.shared
    @ObservedObject var sessions = SessionStore.shared

    static var height: CGFloat {
        let n = items().count
        let h = hero(itemCount: n) != nil
        var parts: [CGFloat] = []
        if h { parts.append(TaskHeroCard.height) }
        if n > 0 { parts.append(AgentList.height(n)) }
        if parts.isEmpty { parts.append(AgentIdleCard<EmptyView, EmptyView>.height) }
        if !AXIsProcessTrusted() { parts.append(22) }
        if Opt.on(Opt.claudeUsage) { parts.append(UsageStrip.height) }
        return parts.reduce(0, +) + CGFloat(parts.count - 1) * Theme.gap
    }

    var body: some View {
        let items = Self.items()
        VStack(alignment: .leading, spacing: Theme.gap) {
            if let t = Self.hero(itemCount: items.count) {
                TaskHeroCard(task: t, accent: .claude, fallback: sourceText(t)) { openTask(t) }
            }
            if !items.isEmpty {
                AgentList(items: items, accent: .claude) { sessions.acknowledgeAll(); claude.markSeen() }
            } else if claude.current == nil {
                AgentIdleCard(ready: tr("Claude ist bereit"),
                              hint: tr("Gib Claude einen Auftrag – hier siehst du dann, was läuft und wer auf dich wartet."),
                              last: claude.history.first) {
                    ClaudeMark(size: 22)
                } buttons: {
                    PillButton(title: tr("Claude öffnen"), symbol: "arrow.up.forward.app", tint: Color.claude.opacity(0.9)) {
                        AppInfo.activate(Const.claudeBundle)
                    }
                }
            }
            if !claude.axTrusted { AXHint(accent: .claude) }
            if Opt.on(Opt.claudeUsage) { ClaudeUsageStrip().frame(height: UsageStrip.height) }
        }
    }

    /// Die große Karte gibt es nur, wenn sie mehr zeigt als die Liste: Schritte, Fortschritt oder eine Aufgabe außerhalb der Liste.
    static func hero(itemCount: Int) -> ClaudeTask? {
        guard let t = ClaudeService.shared.current else { return nil }
        return !t.steps.isEmpty || t.progress != nil || t.source == .mcp || itemCount == 0 ? t : nil
    }

    /// Ein Status je Sitzung, in der etwas passiert – aus derselben Liste wie im Tab, damit die kleine Insel dasselbe zählt.
    static var activeStatuses: [SessionStatus] { items().map(\.status).filter { $0 != .ready } }

    static func items() -> [AgentItem] {
        merge(code: SessionStore.shared.sessions, desktop: ClaudeService.shared.visibleSessions)
    }

    /// Claude-Code-Sitzungen, die in der Claude-App laufen, tauchen auch in deren Seitenleiste auf → zu einem Eintrag zusammenfassen.
    static func merge(code: [ClaudeSession], desktop: [DesktopSession]) -> [AgentItem] {
        let store = SessionStore.shared, claude = ClaudeService.shared
        var rest = desktop

        var out: [AgentItem] = code.map { s in
            let index = s.entrypoint == "cli" ? nil : rest.firstIndex { AgentItem.key($0.name) == AgentItem.key(s.displayName) }
            let twin = index.map { rest.remove(at: $0) }
            var status = store.displayStatus(s)
            // Die App zeigt den Chat als laufend/wartend, der Hook hat es noch nicht gemeldet
            if twin?.state == .waiting { status = .blocked }
            else if twin?.state == .running, status == .ready || status == .done { status = .working }
            let prompt = claude.externalPrompts.first { $0.sessionId == s.sessionId }
            return AgentItem(
                id: s.sessionId, name: s.displayName, status: status,
                statusText: prompt.map { $0.kind == .question ? tr("Rückfrage") : tr("Wartet auf Freigabe") } ?? text(status, s),
                detail: detail(s, status, prompt),
                runningSince: status == .working ? twin?.startedAt : nil,
                timeText: tr("vor \(formatRuntime(Date().timeIntervalSince(s.updatedAt)))"),
                action: prompt.map { $0.kind == .question ? tr("Antworten") : tr("Freigeben") },
                updatedAt: s.updatedAt,
                open: {
                    store.acknowledge(s)
                    if claude.showPending(for: s.sessionId) { return }
                    if let twin { claude.focus(twin) } else { store.open(s) }
                },
                menu: [
                    (tr("Terminal nach vorn"), { claude.focusTerminal(sessionId: s.sessionId) }),
                    (tr("Ordner im Finder zeigen"), { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: s.cwd) }),
                    (tr("Session-ID kopieren"), {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(s.sessionId, forType: .string)
                    }),
                ])
        }
        // „Claude“ ohne Titel ist meist nur das Fenster einer Sitzung, die schon in der Liste steht. Läuft sonst nichts,
        // ist es ein neuer Chat ohne Namen und zählt.
        let blank = rest.filter { $0.name == "Claude" }
        out += rest.filter { $0.name != "Claude" }.map { item(desktop: $0) { claude.focus($0) } }
        let othersActive = out.contains { $0.status == .working || $0.status == .blocked }
        out += blank.filter { out.isEmpty || ($0.state != .done && !othersActive) }.map { item(desktop: $0) { claude.focus($0) } }
        return AgentItem.sorted(out)
    }

    static func item(desktop d: DesktopSession, focus: @escaping (DesktopSession) -> Void) -> AgentItem {
        let status: SessionStatus = d.state == .waiting ? .blocked : (d.state == .running ? .working : (d.isResting() ? .ready : .done))
        return AgentItem(id: d.id, name: d.name, status: status,
                         statusText: status == .blocked ? tr("Wartet auf dich") : (status == .working ? tr("Schreibt …") : (status == .done ? tr("Fertig") : tr("Bereit"))),
                         detail: tr("Chat"),
                         runningSince: d.state == .done ? nil : d.startedAt,
                         timeText: d.state == .done ? tr("vor \(formatRuntime(Date().timeIntervalSince(d.updatedAt)))") : nil,
                         updatedAt: d.updatedAt, open: { focus(d) })
    }

    private static func text(_ st: SessionStatus, _ s: ClaudeSession) -> String {
        switch st {
        case .ready: return tr("Bereit")
        case .working:
            let n = s.subagents ?? 0
            return n > 0 ? tr("Arbeitet · \(n) Sub") : tr("Arbeitet")
        case .blocked: return tr("Wartet auf dich")
        case .done: return tr("Fertig")
        }
    }

    /// Zweite Zeile: worauf die Sitzung wartet bzw. was sie gerade tut
    private static func detail(_ s: ClaudeSession, _ st: SessionStatus, _ p: PermissionPrompt?) -> String {
        if let p { return p.title }
        if st == .blocked, let m = s.message, !m.isEmpty { return m }
        if st == .working, let t = s.tool, !t.isEmpty { return ToolName.readable(t) }
        return s.activity ?? s.project
    }

    private func openTask(_ t: ClaudeTask) {
        if t.source == .desktop, let active = claude.visibleSessions.first(where: { $0.state != .done }) { claude.focus(active) }
        else { AppInfo.activate(Const.claudeBundle) }
    }

    private func sourceText(_ t: ClaudeTask) -> String {
        switch t.source {
        case .desktop: return tr("Schreibt eine Antwort …")
        case .mcp: return tr("Arbeitet an deinem Auftrag …")
        case .code: return tr("Claude Code arbeitet …")
        }
    }
}

/// „mcp__Claude_Code_iOS_Simulator__control“ → „Claude Code iOS Simulator · control“
enum ToolName {
    static func readable(_ t: String) -> String {
        guard t.hasPrefix("mcp__") else { return t }
        return t.dropFirst(5).components(separatedBy: "__")
            .map { $0.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct AXHint: View {
    let accent: Color
    var body: some View {
        Button { AX.requestTrust() } label: {
            Label(tr("Auto-Erkennung aktivieren"), systemImage: "hand.raised.fill")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(accent)
        }
        .buttonStyle(.plain)
        .frame(height: 22)
        .help(tr("Bedienungshilfen erlauben, damit die Notch erkennt, wann Claude antwortet."))
    }
}
