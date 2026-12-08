import SwiftUI
import AppKit

/// Kompakter Punkt-Streifen für Antigravity- & Gemini-CLI-Sessions in der zugeklappten Notch.
struct GeminiSessionDots: View {
    static let maxDots = 8
    @ObservedObject var store = GeminiSessionStore.shared

    var body: some View {
        let list = store.sessions
        HStack(spacing: 4) {
            ForEach(list.prefix(Self.maxDots)) { s in
                SessionDot(status: store.displayStatus(s), size: 7)
            }
            if list.count > Self.maxDots {
                Text("+\(list.count - Self.maxDots)").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.dim)
            }
        }
    }
}

// MARK: - Gemeinsamer Gemini- & Antigravity-Tab („in einem Fenster“)

struct GeminiTabView: View {
    @ObservedObject var gemini = GeminiService.shared
    @ObservedObject var sessions = GeminiSessionStore.shared
    @AppStorage(Opt.geminiUsage) private var showUsage = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let showDesktop = gemini.visibleSessions.count > 1 || (gemini.visibleSessions.count == 1 && gemini.current?.steps.isEmpty != false)
            if !sessions.sessions.isEmpty {
                if let t = gemini.current {
                    HStack(alignment: .top, spacing: 12) {
                        GeminiTaskCard(task: t, compact: true)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if t.source == .desktop {
                                    if let active = gemini.visibleSessions.first(where: { $0.state != .done }) {
                                        gemini.focus(active)
                                    } else {
                                        AppInfo.activate(Const.geminiBundle)
                                    }
                                }
                            }
                        if !t.steps.isEmpty {
                            ClaudeStepsView(task: t, accent: .gemini).frame(width: 240)
                        } else if gemini.visibleSessions.count > 1 {
                            GeminiDesktopSessionsView().frame(width: 240)
                        }
                    }
                    .frame(height: 108)
                }
                GeminiSessionsPanel().frame(maxHeight: .infinity)
            } else if let t = gemini.current {
                HStack(alignment: .top, spacing: 14) {
                    GeminiTaskCard(task: t)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if t.source == .desktop {
                                if let active = gemini.visibleSessions.first(where: { $0.state != .done }) {
                                    gemini.focus(active)
                                } else {
                                    AppInfo.activate(Const.geminiBundle)
                                }
                            }
                        }
                    if showDesktop && t.steps.isEmpty {
                        GeminiDesktopSessionsView().frame(width: 270)
                    } else {
                        ClaudeStepsView(task: t, accent: .gemini).frame(width: 250)
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    GeminiIdleCard().frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showDesktop {
                        GeminiDesktopSessionsView().frame(width: 270)
                    } else {
                        GeminiHistoryView().frame(width: 230)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            if showUsage { GeminiUsageStrip() }
            GeminiFooter()
        }
    }
}

// MARK: - Sessions-Übersicht (Antigravity + Gemini CLI gemeinsam)

struct GeminiSessionsPanel: View {
    @ObservedObject var store = GeminiSessionStore.shared
    @ObservedObject var gemini = GeminiService.shared

    static let rowHeight: CGFloat = 36
    static let spacing: CGFloat = 5
    static let visibleRows = 3

    static func height(for count: Int) -> CGFloat {
        let rows = CGFloat(min((count + 1) / 2, visibleRows))
        return 18 + rows * rowHeight + max(0, rows - 1) * spacing
    }

    private var headerTitle: String {
        let hasAgy = store.sessions.contains { $0.kind == .antigravity }
        let hasCLI = store.sessions.contains { $0.kind == .cli }
        let prefix: String
        if hasAgy && hasCLI { prefix = "Antigravity & Gemini CLI" }
        else if hasAgy { prefix = "Antigravity" }
        else { prefix = "Gemini CLI" }
        return tr("\(prefix) · \(store.sessions.count) Sessions")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SectionLabel(text: headerTitle)
                Spacer(minLength: 0)
                if gemini.activeSessionCount > 0 {
                    HStack(spacing: 4) {
                        GeminiMark(size: 10)
                        Text(tr("Gemini App · \(gemini.activeSessionCount) aktiv"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.gemini)
                    }
                    .onTapGesture { AppInfo.activate(Const.geminiBundle) }
                }
                summary
                if store.sessions.contains(where: { store.displayStatus($0) == .done }) {
                    Button { store.acknowledgeAll() } label: {
                        Text(tr("Alle gesehen")).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.dim)
                    }
                    .buttonStyle(.plain)
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: Self.spacing), GridItem(.flexible(), spacing: Self.spacing)],
                          spacing: Self.spacing) {
                    ForEach(store.sessions) { s in GeminiSessionRow(session: s) }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var summary: some View {
        HStack(spacing: 8) {
            ForEach([SessionStatus.blocked, .working, .done], id: \.self) { st in
                let n = store.sessions.filter { store.displayStatus($0) == st }.count
                if n > 0 {
                    HStack(spacing: 3) {
                        SessionDot(status: st, size: 6)
                        Text("\(n)").font(.system(size: 10.5, weight: .semibold).monospacedDigit()).foregroundStyle(Color.dim)
                    }
                }
            }
        }
    }
}

struct GeminiSessionRow: View {
    let session: GeminiSession
    @ObservedObject var store = GeminiSessionStore.shared
    @ObservedObject var claude = ClaudeService.shared
    @State private var hover = false

    var body: some View {
        let status = store.displayStatus(session)
        HStack(spacing: 8) {
            SessionDot(status: status, size: 8)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Text(session.displayName).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                        .layoutPriority(1)
                    Text(session.kind == .antigravity ? "AGY" : "CLI")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.gemini)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(Color.gemini.opacity(0.16)))
                    Text(statusText(status))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(status == .ready ? Color.dim : status.color)
                        .lineLimit(1)
                }
                Text(secondLine(status))
                    .font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.45)).lineLimit(1)
            }
            Spacer(minLength: 0)
            if pending != nil {
                Text(pending?.kind == .question ? tr("Antworten") : tr("Freigeben"))
                    .font(.system(size: 9.5, weight: .bold)).foregroundStyle(.black)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Color.gemini))
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Text(formatRuntime(session.runtime(now: ctx.date)))
                        .font(.system(size: 9.5).monospacedDigit()).foregroundStyle(Color.white.opacity(0.35))
                }
            }
        }
        .padding(.horizontal, 9)
        .frame(height: GeminiSessionsPanel.rowHeight)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.white.opacity(hover ? 0.12 : (status == .blocked ? 0.09 : 0.05))))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { store.open(session) }
        .help(session.prompt ?? session.cwd)
        .contextMenu {
            Button(session.kind == .antigravity ? tr("Antigravity nach vorn") : tr("Terminal nach vorn")) {
                store.focusSession(session)
            }
            if !session.cwd.isEmpty {
                Button(tr("Ordner im Finder zeigen")) {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: session.cwd)
                }
            }
            Button(tr("Session-ID kopieren")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.sessionId, forType: .string)
            }
        }
    }

    private var pending: PermissionPrompt? {
        claude.externalPrompts.first { $0.provider == .gemini && $0.sessionId == session.sessionId }
    }

    private func statusText(_ status: SessionStatus) -> String {
        if let p = pending { return p.kind == .question ? tr("Rückfrage") : tr("Wartet auf Freigabe") }
        switch status {
        case .ready: return tr("Bereit")
        case .working: return tr("Arbeitet")
        case .blocked: return tr("Wartet auf dich")
        case .done: return ClaudeService.relative(session.updatedAt, now: Date())
        }
    }

    private func secondLine(_ status: SessionStatus) -> String {
        if let p = pending { return p.title }
        if status == .blocked, let m = session.message, !m.isEmpty { return m }
        if status == .working, let t = session.tool, !t.isEmpty { return t }
        return session.prompt ?? session.sourceLabel
    }
}

// MARK: - Laufende Aufgabe & Gemini-Desktop-Fenster

struct GeminiTaskCard: View {
    let task: ClaudeTask
    var compact: Bool = false

    var body: some View {
        Card(padding: compact ? 10 : 14) {
            VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                HStack(spacing: compact ? 9 : 11) {
                    ZStack {
                        if let p = task.effectiveProgress {
                            ProgressRing(progress: p, color: .gemini, lineWidth: compact ? 3 : 3.5)
                                .frame(width: compact ? 30 : 38, height: compact ? 30 : 38)
                        } else {
                            Circle().stroke(Color.gemini.opacity(0.25), lineWidth: compact ? 3 : 3.5)
                                .frame(width: compact ? 30 : 38, height: compact ? 30 : 38)
                        }
                        GeminiGlyph(size: compact ? 13 : 15, spinning: task.state == .running)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.title).font(.system(size: compact ? 13.5 : 15, weight: .semibold)).lineLimit(1)
                        Text(task.state == .waiting ? tr("Wartet auf deine Antwort") : sourceText)
                            .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                            .foregroundStyle(task.state == .waiting ? Color.yellow : Color.gemini)
                    }
                    Spacer(minLength: 0)
                    if compact {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text(formatDuration(ctx.date.timeIntervalSince(task.startedAt)))
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color.gemini)
                        }
                    }
                }
                if let d = task.detail {
                    Text(d)
                        .font(.system(size: compact ? 11.5 : 12.5))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .lineLimit(compact ? 1 : 2)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.25), value: d)
                }
                Spacer(minLength: 0)
                if let p = task.effectiveProgress {
                    ProgressBar(progress: p, color: .gemini, height: compact ? 5 : 7)
                } else {
                    IndeterminateBar(color: .gemini, height: compact ? 5 : 7)
                }
                if !compact {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        HStack(spacing: 14) {
                            stat(tr("Dauer"), formatDuration(ctx.date.timeIntervalSince(task.startedAt)))
                            if let p = task.effectiveProgress { stat(tr("Fortschritt"), tr("\(Int((p * 100).rounded())) %")) }
                            if !task.steps.isEmpty, let c = task.currentStep {
                                stat(tr("Schritt"), "\(min(c + 1, task.steps.count)) / \(task.steps.count)")
                            }
                            if let r = task.remaining(at: ctx.date) { stat(tr("Noch ca."), formatDuration(r)) }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.system(size: 13, weight: .semibold).monospacedDigit())
            Text(label).font(.system(size: 9.5)).foregroundStyle(Color.white.opacity(0.45))
        }
    }

    private var sourceText: String {
        switch task.source {
        case .desktop: return tr("Schreibt eine Antwort …")
        case .mcp: return tr("Arbeitet an deinem Auftrag …")
        case .code: return tr("Antigravity / Gemini CLI arbeitet …")
        }
    }
}

struct GeminiDesktopSessionsView: View {
    @ObservedObject var gemini = GeminiService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionLabel(text: tr("Sitzungen"))
                Spacer()
                let n = gemini.activeSessionCount
                if n > 0 {
                    Text(tr("\(n) aktiv")).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.gemini)
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 5) {
                    ForEach(gemini.visibleSessions) { s in
                        DesktopSessionRow(session: s, accent: .gemini)
                            .onTapGesture { gemini.focus(s) }
                    }
                }
            }
        }
    }
}

// MARK: - Ruhezustand & Verlauf

struct GeminiIdleCard: View {
    @ObservedObject var gemini = GeminiService.shared
    @State private var agyConnected = GeminiService.antigravityIsConnected()
    @State private var cliConnected = GeminiService.geminiCLIIsConnected()

    var body: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                if let last = gemini.history.first {
                    HStack(spacing: 10) {
                        Image(systemName: last.state == .error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 24)).foregroundStyle(last.state == .error ? .red : .green)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(last.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                                Text(ClaudeService.relative(last.finishedAt ?? last.startedAt, now: ctx.date) + tr(" · Dauer ") + formatDuration(last.elapsed))
                                    .font(.system(size: 11.5)).foregroundStyle(Color.dim)
                            }
                        }
                    }
                    if let d = last.detail { Text(d).font(.system(size: 12)).foregroundStyle(Color.dim).lineLimit(2) }
                } else {
                    HStack(spacing: 10) {
                        GeminiMark(size: 21)
                        Text(tr("Antigravity & Gemini sind bereit")).font(.system(size: 14, weight: .semibold))
                    }
                    Text(tr("Zeigt alle laufenden Antigravity-, Gemini-CLI- und Gemini-App-Sitzungen gemeinsam mit Fortschritt, Freigaben und Rückfragen."))
                        .font(.system(size: 12)).foregroundStyle(Color.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                // Kurze Beschriftungen, damit nichts abgeschnitten wird; „Vorschau“ nur, wenn Platz ist
                ViewThatFits(in: .horizontal) {
                    buttons(preview: true)
                    buttons(preview: false)
                }
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .onAppear {
                agyConnected = GeminiService.antigravityIsConnected()
                cliConnected = GeminiService.geminiCLIIsConnected()
            }
        }
    }
}

extension GeminiIdleCard {
    @ViewBuilder
    func buttons(preview: Bool) -> some View {
        HStack(spacing: 8) {
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Const.antigravityBundle) != nil {
                PillButton(title: "Antigravity", symbol: "arrow.up.forward.app", tint: Color.gemini.opacity(0.88)) {
                    AppInfo.activate(Const.antigravityBundle)
                }
                .help(tr("Antigravity öffnen"))
            }
            if GeminiService.geminiAppIsInstalled {
                PillButton(title: "Gemini", symbol: "sparkles", tint: Color.white.opacity(0.14)) {
                    AppInfo.activate(Const.geminiBundle)
                }
                .help(tr("Gemini öffnen"))
            }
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
            if preview {
                PillButton(title: tr("Vorschau"), symbol: "play.fill") { gemini.demo() }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct GeminiHistoryView: View {
    @ObservedObject var gemini = GeminiService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: tr("Erledigt"))
            if gemini.history.isEmpty {
                Text(tr("Noch keine Aufgaben")).font(.system(size: 11.5)).foregroundStyle(Color.white.opacity(0.4))
            }
            ForEach(gemini.history.prefix(4)) { t in
                HStack(spacing: 7) {
                    Image(systemName: t.state == .error ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(t.state == .error ? .red : .green)
                    Text(t.title).font(.system(size: 11.5)).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(formatDuration(t.elapsed))
                        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Color.white.opacity(0.4))
                }
            }
            Spacer(minLength: 0)
        }
    }
}

struct GeminiFooter: View {
    @ObservedObject var gemini = GeminiService.shared
    @ObservedObject var claude = ClaudeService.shared

    var body: some View {
        HStack(spacing: 8) {
            GeminiMark(size: 11)
            Text(tr("Gemini als Haupt-Tab")).font(.system(size: 11, weight: .semibold))
            HStack(spacing: 2) {
                ForEach(ClaudePrimaryMode.allCases) { m in
                    let sel = gemini.primaryMode == m
                    Button { withAnimation(.easeInOut(duration: 0.15)) { gemini.primaryMode = m } } label: {
                        Text(m.title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(sel ? Color.black : Color.white.opacity(0.7))
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(sel ? Color.gemini : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            Spacer(minLength: 0)
            if !claude.axTrusted && GeminiService.geminiAppIsInstalled {
                Button { AX.requestTrust() } label: {
                    Label(tr("Auto-Erkennung aktivieren"), systemImage: "hand.raised.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.gemini)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
