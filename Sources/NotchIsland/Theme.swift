import SwiftUI
import AppKit

/// Maße, die alle Tabs teilen – eine Stelle statt vieler einzelner Zahlen.
enum Theme {
    static let contentTop: CGFloat = 8
    static let contentBottom: CGFloat = 14
    static let side: CGFloat = 16
    static let gap: CGFloat = 8
    static let radius: CGFloat = 14
}

extension View {
    /// Weicher Auslauf am unteren Rand scrollbarer Listen – statt hart abgeschnittener Zeilen.
    func fadingBottom(_ on: Bool = true, height: CGFloat = 16) -> some View {
        mask(VStack(spacing: 0) {
            Color.black
            LinearGradient(colors: [.black, .black.opacity(on ? 0.05 : 1)], startPoint: .top, endPoint: .bottom).frame(height: height)
        })
    }
}

// MARK: - Statuspunkte in der kleinen Insel

/// Ein Punkt je Sitzung, in der etwas passiert (arbeitet, wartet, frisch fertig). Ruhende Sitzungen zählen nicht –
/// ab fünf Punkten zweizeilig, damit die Insel schmal bleibt, ab neun als Zahl.
struct StatusDots: View {
    let statuses: [SessionStatus]
    static let maxDots = 8

    static func columns(_ n: Int) -> Int { n <= 4 ? max(1, n) : Int(ceil(Double(min(n, maxDots)) / 2)) }
    static func width(_ n: Int) -> CGFloat { n > maxDots ? 48 : max(30, CGFloat(columns(n)) * 11 + 16) }

    var body: some View {
        if statuses.count > Self.maxDots {
            HStack(spacing: 4) {
                SessionDot(status: statuses[0], size: 7)   // das Dringendste
                Text("\(statuses.count)").font(.system(size: 12, weight: .bold).monospacedDigit()).foregroundStyle(.white)
            }
        } else {
            let cols = Self.columns(statuses.count)
            VStack(alignment: .leading, spacing: 4) {
                row(Array(statuses.prefix(cols)), size: statuses.count > 4 ? 6 : 7)
                if statuses.count > 4 { row(Array(statuses.dropFirst(cols)), size: 6) }
            }
        }
    }

    private func row(_ l: [SessionStatus], size: CGFloat) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(l.enumerated()), id: \.offset) { _, s in SessionDot(status: s, size: size) }
        }
    }
}

extension Array where Element == SessionStatus {
    /// Läuft oder wartet – ohne die fertigen
    var busyCount: Int { filter { $0 == .working || $0 == .blocked }.count }
}

extension SessionStatus {
    /// Reihenfolge in Listen: wartet auf dich → arbeitet → fertig → bereit
    var urgency: Int {
        switch self {
        case .blocked: return 0
        case .working: return 1
        case .done: return 2
        case .ready: return 3
        }
    }
}

// MARK: - Sitzungsliste (Claude und Gemini gemeinsam)

/// Eine Sitzung in der Liste – egal ob Desktop-Chat, Claude Code, Antigravity oder Gemini CLI.
struct AgentItem: Identifiable {
    let id: String
    var name: String
    var badge: String?
    var status: SessionStatus
    var statusText: String
    var detail: String
    /// Zeit rechts: laufende Dauer seit … bzw. fertiger Text
    var runningSince: Date?
    var timeText: String?
    /// Beschriftung des Knopfs, wenn die Sitzung auf eine Antwort in der Insel wartet
    var action: String?
    var updatedAt: Date
    var open: () -> Void
    var menu: [(String, () -> Void)] = []

    /// Dringendes zuerst, sonst das zuletzt Benutzte
    static func sorted(_ items: [AgentItem]) -> [AgentItem] {
        items.sorted { a, b in
            a.status.urgency != b.status.urgency ? a.status.urgency < b.status.urgency : a.updatedAt > b.updatedAt
        }
    }

    /// Gleicher Chat, zwei Quellen (Seitenleiste der App und Claude Code)? Vergleich ohne Groß/Klein und Randleerzeichen.
    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct AgentList: View {
    let items: [AgentItem]
    let accent: Color
    var acknowledgeAll: (() -> Void)?

    static let rowHeight: CGFloat = 40
    static let spacing: CGFloat = 6
    static let headerHeight: CGFloat = 16
    /// So viele Zeilen (zu je zwei Sitzungen) sind ohne Scrollen sichtbar
    static let maxRows = 4

    static func height(_ count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let rows = CGFloat(min((count + 1) / 2, maxRows))
        return headerHeight + 6 + rows * rowHeight + (rows - 1) * spacing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ForEach([SessionStatus.blocked, .working, .done, .ready], id: \.self) { st in
                    let n = items.filter { $0.status == st }.count
                    if n > 0 {
                        HStack(spacing: 4) {
                            SessionDot(status: st, size: 6)
                            Text("\(n) \(Self.word(st))").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Color.dim)
                        }
                    }
                }
                Spacer(minLength: 0)
                if let acknowledgeAll, items.contains(where: { $0.status == .done }) {
                    Button(action: acknowledgeAll) {
                        Text(tr("Alle gesehen")).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(height: Self.headerHeight)
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: Self.spacing), GridItem(.flexible(), spacing: Self.spacing)],
                          spacing: Self.spacing) {
                    ForEach(items) { AgentRow(item: $0, accent: accent) }
                }
            }
            .fadingBottom(items.count > Self.maxRows * 2)
        }
    }

    static func word(_ s: SessionStatus) -> String {
        switch s {
        case .blocked: return tr("wartet auf dich")
        case .working: return tr("läuft")
        case .done: return tr("fertig")
        case .ready: return tr("bereit")
        }
    }
}

struct AgentRow: View {
    let item: AgentItem
    let accent: Color
    @State private var hover = false

    var body: some View {
        let quiet = item.status == .ready
        HStack(spacing: 9) {
            SessionDot(status: item.status, size: 8)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(item.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if let b = item.badge {
                        Text(b).font(.system(size: 8.5, weight: .bold)).foregroundStyle(accent)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(accent.opacity(0.16)))
                    }
                }
                HStack(spacing: 4) {
                    if !quiet {
                        Text(item.statusText).foregroundStyle(item.status.color).fontWeight(.medium).layoutPriority(1)
                    }
                    Text(quiet || item.detail.isEmpty ? item.detail : "· " + item.detail).foregroundStyle(Color.white.opacity(0.5))
                }
                .font(.system(size: 10.5)).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let a = item.action {
                Text(a).font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(accent))
            } else if hover {
                Image(systemName: "arrow.up.forward").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.dim)
            } else if let since = item.runningSince {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(formatDuration(ctx.date.timeIntervalSince(since)))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit()).foregroundStyle(item.status.color)
                }
            } else if let t = item.timeText {
                Text(t).font(.system(size: 10).monospacedDigit()).foregroundStyle(Color.white.opacity(0.35))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: AgentList.rowHeight)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(item.status == .blocked ? item.status.color.opacity(hover ? 0.24 : 0.15) : Color.white.opacity(hover ? 0.13 : (quiet ? 0.045 : 0.08))))
        .opacity(quiet && !hover ? 0.8 : 1)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: item.open)
        .help(item.detail.isEmpty ? item.name : item.detail)
        .contextMenu {
            ForEach(Array(item.menu.enumerated()), id: \.offset) { _, m in Button(m.0, action: m.1) }
        }
    }
}

/// Karte für eine Aufgabe mit Zwischenständen: Titel, aktueller Schritt, Zeit, segmentierter Fortschritt.
struct TaskHeroCard: View {
    let task: ClaudeTask
    let accent: Color
    let fallback: String
    var open: () -> Void
    static let height: CGFloat = 74

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                Group {
                    if accent == .gemini { GeminiGlyph(size: 17, spinning: task.state == .running) }
                    else { ClaudeGlyph(size: 17, spinning: task.state == .running) }
                }
                .frame(width: 30, height: 30)
                .background(Circle().fill(accent.opacity(0.16)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(task.title).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                    Text(subtitle).font(.system(size: 11)).lineLimit(1)
                        .foregroundStyle(task.state == .waiting ? SessionStatus.blocked.color : Color.dim)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.25), value: subtitle)
                }
                Spacer(minLength: 0)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(formatDuration(ctx.date.timeIntervalSince(task.startedAt)))
                            .font(.system(size: 13.5, weight: .semibold).monospacedDigit()).foregroundStyle(accent)
                        if let r = task.remaining(at: ctx.date) {
                            Text(tr("noch ca. \(formatDuration(r))")).font(.system(size: 10).monospacedDigit()).foregroundStyle(Color.dim)
                        }
                    }
                }
            }
            if task.steps.count > 1 {
                HStack(spacing: 3) {
                    ForEach(Array(task.steps.enumerated()), id: \.offset) { i, s in
                        let cur = task.currentStep ?? 0
                        Capsule().fill(i < cur ? accent : (i == cur ? accent.opacity(0.65) : Color.white.opacity(0.14)))
                            .help(s)
                    }
                }
                .frame(height: 5)
            } else if let p = task.effectiveProgress {
                ProgressBar(progress: p, color: accent, height: 5)
            } else {
                IndeterminateBar(color: accent, height: 5)
            }
        }
        .padding(11)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Color.cardFill))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
    }

    private var subtitle: String {
        if task.state == .waiting { return tr("Wartet auf deine Antwort") }
        if let c = task.currentStep, task.steps.indices.contains(c) {
            return tr("Schritt \(c + 1) von \(task.steps.count)") + " · " + (task.detail ?? task.steps[c])
        }
        return task.detail ?? fallback
    }
}

/// Wenn nichts läuft: zuletzt Erledigtes und ein Knopf zur App.
struct AgentIdleCard<Icon: View, Buttons: View>: View {
    let ready: String
    let hint: String
    let last: ClaudeTask?
    @ViewBuilder var icon: Icon
    @ViewBuilder var buttons: Buttons
    static var height: CGFloat { 58 }

    var body: some View {
        HStack(spacing: 11) {
            icon.frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(last.map(\.title) ?? ready).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let last {
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        Text(ClaudeService.relative(last.finishedAt ?? last.startedAt, now: ctx.date) + tr(" · Dauer ") + formatDuration(last.elapsed))
                            .font(.system(size: 11)).foregroundStyle(last.state == .error ? Color.red : Color.dim).lineLimit(1)
                    }
                } else {
                    Text(hint).font(.system(size: 11)).foregroundStyle(Color.dim).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            buttons
        }
        .padding(.horizontal, 12)
        .frame(height: AgentIdleCard<EmptyView, EmptyView>.height)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Color.cardFill))
    }
}

/// Ein Nutzungslimit in einer Zeile: Name, Balken, Prozent – Zurücksetzen-Zeit, wenn Platz ist, sonst als Hinweis beim Zeigen.
struct LimitCell: View {
    let label: String
    let utilization: Double
    let color: Color
    let reset: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(showReset: true)
            row(showReset: false)
        }
        .frame(maxWidth: .infinity)
        .help(reset)
    }

    private func row(showReset: Bool) -> some View {
        HStack(spacing: 7) {
            Text(label).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.dim).lineLimit(1).fixedSize()
            ProgressBar(progress: utilization / 100, color: color, height: 5).frame(minWidth: showReset ? 60 : 24)
            Text("\(Int(utilization.rounded())) %").font(.system(size: 10.5, weight: .bold).monospacedDigit())
                .foregroundStyle(color).fixedSize()
            if showReset, !reset.isEmpty {
                Text(reset).font(.system(size: 9.5)).foregroundStyle(Color.white.opacity(0.4)).lineLimit(1).fixedSize()
            }
        }
    }
}

enum UsageStrip {
    static let height: CGFloat = 34
}

// MARK: - Tab-Leiste

/// Maße der Tab-Leiste: gleich breite Symbole, nur der gewählte Tab zeigt zusätzlich seinen Namen.
enum TabStrip {
    static let slot: CGFloat = 27
    static let edge: CGFloat = 12
    static let controls: CGFloat = 58   // Stecknadel und Einstellungen

    private static var cache: [String: CGFloat] = [:]
    static func labelWidth(_ t: IslandTab) -> CGFloat {
        let s = t.shortTitle
        if let w = cache[s] { return w }
        let w = ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width) + 9
        cache[s] = w
        return w
    }

    /// Platzbedarf einer Seite – mit dem längsten Namen gerechnet, damit sich die Breite beim Wechseln nicht ändert.
    static func width(of tabs: [IslandTab]) -> CGFloat {
        CGFloat(tabs.count) * slot + (tabs.map(labelWidth).max() ?? 0)
    }
}
