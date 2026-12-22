import SwiftUI
import AppKit

/// Gemini-Tab: Antigravity, Gemini CLI und Gemini-App in einer Liste, darunter die Limits. Aufbau wie der Claude-Tab.
struct GeminiTabView: View {
    @ObservedObject var gemini = GeminiService.shared
    @ObservedObject var sessions = GeminiSessionStore.shared
    @ObservedObject var claude = ClaudeService.shared
    @AppStorage(Opt.geminiUsage) private var showUsage = true
    @State private var agyConnected = GeminiService.antigravityIsConnected()
    @State private var cliConnected = GeminiService.geminiCLIIsConnected()

    static var height: CGFloat {
        let n = items().count
        var parts: [CGFloat] = []
        if hero(itemCount: n) != nil { parts.append(TaskHeroCard.height) }
        if n > 0 { parts.append(AgentList.height(n)) }
        if parts.isEmpty { parts.append(AgentIdleCard<EmptyView, EmptyView>.height) }
        if !AXIsProcessTrusted() && GeminiService.geminiAppIsInstalled { parts.append(22) }
        if Opt.on(Opt.geminiUsage) { parts.append(UsageStrip.height) }
        return parts.reduce(0, +) + CGFloat(parts.count - 1) * Theme.gap
    }

    var body: some View {
        let items = Self.items()
        VStack(alignment: .leading, spacing: Theme.gap) {
            if let t = Self.hero(itemCount: items.count) {
                TaskHeroCard(task: t, accent: .gemini, fallback: sourceText(t)) { openTask(t) }
            }
            if !items.isEmpty {
                AgentList(items: items, accent: .gemini) { sessions.acknowledgeAll(); gemini.markSeen() }
            } else if gemini.current == nil {
                AgentIdleCard(ready: tr("Antigravity & Gemini sind bereit"),
                              hint: tr("Zeigt alle laufenden Antigravity-, Gemini-CLI- und Gemini-App-Sitzungen."),
                              last: gemini.history.first) {
                    GeminiMark(size: 21)
                } buttons: { buttons }
            }
            if !claude.axTrusted && GeminiService.geminiAppIsInstalled { AXHint(accent: .gemini) }
            if showUsage { GeminiUsageStrip().frame(height: UsageStrip.height) }
        }
        .onAppear {
            agyConnected = GeminiService.antigravityIsConnected()
            cliConnected = GeminiService.geminiCLIIsConnected()
        }
    }

    static func hero(itemCount: Int) -> ClaudeTask? {
        guard let t = GeminiService.shared.current else { return nil }
        return !t.steps.isEmpty || t.progress != nil || t.source == .mcp || itemCount == 0 ? t : nil
    }

    static var activeStatuses: [SessionStatus] { items().map(\.status).filter { $0 != .ready } }

    static func items() -> [AgentItem] {
        let store = GeminiSessionStore.shared, gemini = GeminiService.shared, claude = ClaudeService.shared
        var out: [AgentItem] = store.sessions.map { s in
            let status = store.displayStatus(s)
            let prompt = claude.externalPrompts.first { $0.provider == .gemini && $0.sessionId == s.sessionId }
            let statusText: String
            switch status {
            case .ready: statusText = tr("Bereit")
            case .working: statusText = tr("Arbeitet")
            case .blocked: statusText = tr("Wartet auf dich")
            case .done: statusText = tr("Fertig")
            }
            var detail = s.prompt ?? s.sourceLabel
            if let prompt { detail = prompt.title }
            else if status == .blocked, let m = s.message, !m.isEmpty { detail = m }
            else if status == .working, let t = s.tool, !t.isEmpty { detail = ToolName.readable(t) }
            // Antigravity meldet oft keinen Titel – dann ist die letzte Frage der bessere Name als „Antigravity“ in jeder Zeile
            var name = s.displayName
            if name == "Antigravity" || name == "Gemini CLI", let q = s.prompt, !q.isEmpty {
                name = q
                if detail == q { detail = s.cwd.isEmpty ? s.sourceLabel : (s.cwd as NSString).lastPathComponent }
            }
            var menu: [(String, () -> Void)] = [
                (s.kind == .antigravity ? tr("Antigravity nach vorn") : tr("Terminal nach vorn"), { store.focusSession(s) }),
            ]
            if !s.cwd.isEmpty {
                menu.append((tr("Ordner im Finder zeigen"), { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: s.cwd) }))
            }
            menu.append((tr("Session-ID kopieren"), {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(s.sessionId, forType: .string)
            }))
            return AgentItem(id: s.sessionId, name: name, badge: s.kind == .antigravity ? "AGY" : "CLI", status: status,
                             statusText: prompt.map { $0.kind == .question ? tr("Rückfrage") : tr("Wartet auf Freigabe") } ?? statusText,
                             detail: detail, timeText: tr("vor \(formatRuntime(Date().timeIntervalSince(s.updatedAt)))"),
                             action: prompt.map { $0.kind == .question ? tr("Antworten") : tr("Freigeben") },
                             updatedAt: s.updatedAt, open: { store.open(s) }, menu: menu)
        }
        let desktop = gemini.visibleSessions
        let named = !out.isEmpty || desktop.count > 1
        out += desktop.filter { !(named && $0.name == "Gemini" && $0.state == .done) }
            .map { ClaudeTabView.item(desktop: $0) { gemini.focus($0) } }
        return AgentItem.sorted(out)
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            if GeminiService.antigravityIsInstalled && !agyConnected {
                PillButton(title: tr("Verbinden"), symbol: "link", tint: Color.gemini.opacity(0.28)) {
                    _ = GeminiService.connectAntigravity()
                    agyConnected = GeminiService.antigravityIsConnected()
                }
                .help(tr("Antigravity verbinden"))
            } else if GeminiService.geminiCLIIsInstalled && !cliConnected {
                PillButton(title: tr("Verbinden"), symbol: "terminal", tint: Color.gemini.opacity(0.28)) {
                    _ = GeminiService.connectGeminiCLI()
                    cliConnected = GeminiService.geminiCLIIsConnected()
                }
                .help(tr("Gemini CLI verbinden"))
            }
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Const.antigravityBundle) != nil {
                PillButton(title: "Antigravity", symbol: "arrow.up.forward.app", tint: Color.gemini.opacity(0.88)) {
                    AppInfo.activate(Const.antigravityBundle)
                }
            }
            if GeminiService.geminiAppIsInstalled {
                PillButton(title: "Gemini", tint: Color.white.opacity(0.14)) { AppInfo.activate(Const.geminiBundle) }
            }
        }
        .fixedSize()
    }

    private func openTask(_ t: ClaudeTask) {
        if t.source == .desktop, let active = gemini.visibleSessions.first(where: { $0.state != .done }) { gemini.focus(active) }
        else { AppInfo.activate(t.source == .desktop ? Const.geminiBundle : Const.antigravityBundle) }
    }

    private func sourceText(_ t: ClaudeTask) -> String {
        switch t.source {
        case .desktop: return tr("Schreibt eine Antwort …")
        case .mcp: return tr("Arbeitet an deinem Auftrag …")
        case .code: return tr("Antigravity / Gemini CLI arbeitet …")
        }
    }
}
