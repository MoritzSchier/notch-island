import SwiftUI
import AppKit
import EventKit

struct ExpandedView: View {
    @ObservedObject var model = IslandModel.shared

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar().frame(height: model.notchSize.height)
            ZStack(alignment: .top) {
                if model.dropMode {
                    DropZoneView().transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    switch model.tab {
                    case .home: HomeView().transition(.opacity)
                    case .shelf: ShelfView().transition(.opacity)
                    case .timer: TimerTabView().transition(.opacity)
                    case .pomodoro: PomodoroTabView().transition(.opacity)
                    case .claude: ClaudeTabView().transition(.opacity)
                    case .gemini: GeminiTabView().transition(.opacity)
                    case .web: WebTabView().transition(.opacity)
                    case .colors: ColorTabView().transition(.opacity)
                    case .mirror: MirrorTabView().transition(.opacity)
                    case .audio: AudioTabView().transition(.opacity)
                    case .widgets: WidgetsView().transition(.opacity)
                    case .agenda: AgendaTabView().transition(.opacity)
                    }
                }
            }
            .padding(.horizontal, Theme.side)
            .padding(.top, Theme.contentTop)
            .padding(.bottom, Theme.contentBottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(.easeInOut(duration: 0.18), value: model.tab)
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.dropMode)
        }
    }
}

struct HeaderBar: View {
    @ObservedObject var model = IslandModel.shared
    @ObservedObject var claude = ClaudeService.shared
    @ObservedObject var sessions = SessionStore.shared
    @ObservedObject var gemini = GeminiService.shared
    @ObservedObject var geminiSessions = GeminiSessionStore.shared
    @ObservedObject var shelf = ShelfStore.shared
    @ObservedObject var timers = TimerService.shared
    @ObservedObject var sp = SemesterPlanerPomodoro.shared

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                // Dezenter Hinweis für den leeren Flügel, während ein Tab gezogen wird
                if model.draggingTab != nil {
                    if model.rightOrderedTabs.isEmpty {
                        dropHint.offset(x: Self.rightStart(width: w, count: 1) - 10)
                    } else if model.leftTabs.isEmpty {
                        dropHint.offset(x: TabStrip.edge)
                    }
                }

                // Eine gemeinsame ForEach für links & rechts, damit DragGesture beim Ziehen über die Notch nie abbricht
                ForEach(model.orderedTabs) { t in
                    TabButton(tab: t, dot: dot(for: t), headerWidth: w)
                        .offset(x: tabX(for: t, width: w))
                }

                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    IconButton(symbol: model.pinned ? "pin.fill" : "pin", active: model.pinned, help: tr("Geöffnet lassen")) {
                        model.pinned.toggle()
                    }
                    SettingsPill {
                        (NSApp.delegate as? AppDelegate)?.openSettings()
                    }
                }
                .padding(.trailing, TabStrip.edge)
            }
            .frame(width: w, height: geo.size.height, alignment: .leading)
            .padding(.top, 2)
            .coordinateSpace(name: "headerbar")
        }
    }

    private var dropHint: some View {
        Capsule()
            .strokeBorder(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            .frame(width: 44, height: 20)
    }

    /// Rechte Tabs stehen rechtsbündig vor Stecknadel und Einstellungen
    static func rightStart(width: CGFloat, count: Int, label: CGFloat = 0) -> CGFloat {
        width - TabStrip.edge - TabStrip.controls - 6 - CGFloat(count) * TabStrip.slot - label
    }

    /// Name des gewählten Tabs – beim Umsortieren ausgeblendet, damit alle Plätze gleich breit sind
    private var openLabel: IslandTab? { model.draggingTab == nil && !model.dropMode ? model.tab : nil }

    private func tabX(for t: IslandTab, width: CGFloat) -> CGFloat {
        func x(in tabs: [IslandTab], start: CGFloat) -> CGFloat? {
            guard let i = tabs.firstIndex(of: t) else { return nil }
            let before = openLabel.flatMap { tabs.firstIndex(of: $0) }.map { $0 < i } ?? false
            return start + CGFloat(i) * TabStrip.slot + (before ? TabStrip.labelWidth(model.tab) : 0)
        }
        if let v = x(in: model.leftTabs, start: TabStrip.edge) { return v }
        let right = model.rightOrderedTabs
        let label = openLabel.map { right.contains($0) ? TabStrip.labelWidth($0) : 0 } ?? 0
        return x(in: right, start: Self.rightStart(width: width, count: right.count, label: label)) ?? TabStrip.edge
    }

    private func dot(for t: IslandTab) -> Color? {
        switch t {
        case .claude:
            if sessions.sessions.contains(where: { sessions.displayStatus($0) == .blocked }) { return SessionStatus.blocked.color }
            if claude.current != nil || sessions.sessions.contains(where: { sessions.displayStatus($0) == .working }) { return .claude }
            if sessions.sessions.contains(where: { sessions.displayStatus($0) == .done }) { return SessionStatus.done.color }
            return nil
        case .gemini:
            if geminiSessions.sessions.contains(where: { geminiSessions.displayStatus($0) == .blocked }) { return SessionStatus.blocked.color }
            if gemini.current != nil || geminiSessions.sessions.contains(where: { geminiSessions.displayStatus($0) == .working }) { return .gemini }
            if geminiSessions.sessions.contains(where: { geminiSessions.displayStatus($0) == .done }) { return SessionStatus.done.color }
            return nil
        case .timer: return timers.hasActive ? .orange : nil
        case .pomodoro: return sp.active?.accentColor(at: Date())
        case .agenda:
            if CalendarService.shared.source == .semesterplaner, !model.isVisible(.pomodoro), let active = sp.active {
                return active.accentColor(at: Date())
            }
            return nil
        case .shelf: return shelf.items.isEmpty ? nil : .blue
        default: return nil
        }
    }
}

struct TabButton: View {
    let tab: IslandTab
    var dot: Color?
    var headerWidth: CGFloat = 700
    @ObservedObject var model = IslandModel.shared
    @State private var hover = false

    var body: some View {
        let selected = model.tab == tab && !model.dropMode
        let dragging = model.draggingTab == tab
        let labelled = selected && model.draggingTab == nil
        HStack(spacing: 5) {
            Group {
                if tab == .claude {
                    ClaudeLogo().fill(tint(selected)).frame(width: 13, height: 13)
                } else if tab == .gemini {
                    GeminiLogo().fill(tint(selected)).frame(width: 13, height: 13)
                } else {
                    Image(systemName: tab.icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint(selected))
                }
            }
            .frame(width: 16)
            if labelled {
                Text(tab.shortTitle).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).fixedSize()
                    .transition(.opacity)
            }
        }
        .frame(width: TabStrip.slot - 1 + (labelled ? TabStrip.labelWidth(tab) : 0), height: 23)
        .background(Capsule().fill(Color.white.opacity(dragging ? 0.25 : (selected ? 0.17 : (hover ? 0.09 : 0)))))
        .overlay(alignment: .topTrailing) {
            if let dot, !labelled { Circle().fill(dot).frame(width: 6, height: 6).offset(x: -2, y: 1) }
        }
        .scaleEffect(dragging ? 1.15 : 1)
        .zIndex(dragging ? 10 : 0)
        .contentShape(Capsule())
        .onTapGesture {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.tab = tab }
        }
        .onHover { hover = $0 }
        .help(tab.title + tr(" · zum Umsortieren ziehen"))
        // Eigenes Ziehen innerhalb der gesamten Kopfzeile (links ↔ rechts über die Notch)
        .gesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named("headerbar"))
                .onChanged { v in
                    if model.draggingTab == nil { withAnimation(.easeOut(duration: 0.12)) { model.draggingTab = tab }; haptic() }
                    let rightSide = v.location.x >= headerWidth / 2
                    let right = model.rightOrderedTabs
                    let start = rightSide
                        ? HeaderBar.rightStart(width: headerWidth, count: right.contains(tab) ? right.count : right.count + 1)
                        : TabStrip.edge
                    let rawSlot = Int(((v.location.x - start) / TabStrip.slot).rounded(.down))
                    var changed = false
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        changed = model.placeTab(tab, rightSide: rightSide, index: rawSlot)
                    }
                    if changed { haptic() }
                }
                .onEnded { _ in withAnimation(.easeOut(duration: 0.15)) { model.draggingTab = nil } }
        )
    }

    private func tint(_ selected: Bool) -> Color { Color.white.opacity(selected ? 1 : (hover ? 0.92 : 0.62)) }
}

// MARK: - Start

/// Start: oben, was gerade spielt und als Nächstes ansteht – unten Lautstärke und alles, was gerade läuft.
struct HomeView: View {
    @ObservedObject var calls = CallMonitor.shared
    @ObservedObject var media = MediaController.shared
    @AppStorage(Opt.homeMedia) private var showMediaCard = true
    @AppStorage(Opt.homeVolume) private var showVolume = true
    @AppStorage(Opt.homeUpNext) private var showUpNext = true

    /// Nur Termine brauchen weniger Höhe als Cover oder Anruf
    static var cardHeight: CGFloat {
        CallMonitor.shared.active != nil || (Opt.on(Opt.homeMedia) && (MediaController.shared.now != nil || !Opt.on(Opt.homeUpNext))) ? 76 : 54
    }
    static let rowHeight: CGFloat = 26

    private static var showsCards: Bool { Opt.on(Opt.homeMedia) || Opt.on(Opt.homeUpNext) || CallMonitor.shared.active != nil }
    static var height: CGFloat { (showsCards ? cardHeight + Theme.gap : 0) + rowHeight }

    var body: some View {
        let playing = showMediaCard && media.now != nil
        let right = calls.active != nil || showUpNext
        VStack(spacing: Theme.gap) {
            if showMediaCard || right {
                HStack(spacing: Theme.gap) {
                    // Spielt nichts, gehört der Platz den Terminen
                    if playing || (showMediaCard && !right) {
                        MediaCard().frame(maxWidth: .infinity)
                    }
                    if calls.active != nil { CallCard().frame(maxWidth: .infinity) }
                    else if showUpNext { UpNextCard(wide: !playing).frame(maxWidth: playing ? 264 : .infinity) }
                }
                .frame(height: Self.cardHeight)
            }
            HStack(spacing: 14) {
                if showVolume { VolumeRow().frame(maxWidth: 230) }
                Spacer(minLength: 0)
                QuickChips(launchers: showMediaCard && media.now == nil)
            }
            .frame(height: Self.rowHeight)
        }
    }
}

/// Kurzinfos in der unteren Zeile: laufender Timer, Claude/Gemini, Ablage, ungelesene Apps. Nur, was es gerade gibt.
struct QuickChips: View {
    let launchers: Bool
    @ObservedObject var model = IslandModel.shared
    @ObservedObject var timers = TimerService.shared
    @ObservedObject var claude = ClaudeService.shared
    @ObservedObject var sessions = SessionStore.shared
    @ObservedObject var shelf = ShelfStore.shared
    @ObservedObject var badges = DockBadgeMonitor.shared

    var body: some View {
        HStack(spacing: 6) {
            if timers.hasActive {
                chip(.timer) {
                    Image(systemName: "timer").foregroundStyle(.orange)
                    TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                        Text(timers.timers.first.map { formatCompact($0.remaining(at: ctx.date).rounded(.up)) } ?? formatCompact(timers.swElapsed(at: ctx.date)))
                            .monospacedDigit()
                    }
                }
            }
            let items = model.isVisible(.claude) ? ClaudeTabView.items() : []
            let waiting = items.filter { $0.status == .blocked }.count
            let running = items.filter { $0.status == .working }.count
            if waiting + running > 0 {
                chip(.claude) {
                    ClaudeMark(size: 11)
                    Text(waiting > 0 ? tr("\(waiting) wartet") : tr("\(running) läuft"))
                        .foregroundStyle(waiting > 0 ? SessionStatus.blocked.color : .white)
                }
            }
            if !shelf.items.isEmpty, model.isVisible(.shelf) {
                chip(.shelf) {
                    Image(systemName: "tray.full.fill").foregroundStyle(.blue)
                    Text("\(shelf.items.count)")
                }
            }
            ForEach(badges.badges.prefix(4)) { b in
                Button { AppInfo.activate(b.bundleID) } label: {
                    AppIconView(bundleID: b.bundleID, size: 21)
                        .overlay(alignment: .topTrailing) {
                            Text(b.label.count > 2 ? "99+" : b.label)
                                .font(.system(size: 8, weight: .bold)).padding(.horizontal, 3).padding(.vertical, 0.5)
                                .background(Capsule().fill(Color.red)).fixedSize().offset(x: 6, y: -3)
                        }
                        .padding(.trailing, 5)
                }
                .buttonStyle(PressableStyle())
                .help(b.name)
            }
            if launchers {
                ForEach([Const.spotify, Const.music].filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }, id: \.self) { id in
                    Button { AppInfo.activate(id) } label: { AppIconView(bundleID: id, size: 21) }
                        .buttonStyle(PressableStyle()).help(AppInfo.name(id))
                }
            }
        }
    }

    private func chip<V: View>(_ tab: IslandTab, @ViewBuilder content: () -> V) -> some View {
        Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.tab = tab } } label: {
            HStack(spacing: 5) { content() }
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 9).frame(height: 24)
                .background(Capsule().fill(Color.cardFill))
                .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle())
    }
}

/// Was gerade spielt, mit Steuerung.
struct MediaCard: View {
    @ObservedObject var media = MediaController.shared

    var body: some View {
        HStack(spacing: 11) {
            if let np = media.now {
                ArtworkView(size: 58, radius: 10)
                    .overlay(alignment: .bottomTrailing) {
                        AppIconView(bundleID: np.appBundleID, size: 18)
                            .shadow(color: .black.opacity(0.4), radius: 2)
                            .offset(x: 5, y: 5)
                    }
                    .scaleEffect(np.isPlaying ? 1 : 0.94)
                    .animation(.spring(response: 0.4, dampingFraction: 0.6), value: np.isPlaying)
                    .onTapGesture { AppInfo.activate(np.appBundleID) }
                    .help(tr("\(np.sourceName) öffnen"))
                VStack(alignment: .leading, spacing: 0) {
                    Text(np.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(np.artist.isEmpty ? np.sourceName : np.artist)
                        .font(.system(size: 11)).foregroundStyle(Color.dim).lineLimit(1)
                    Spacer(minLength: 0)
                    HStack(spacing: 2) {
                        MediaButton(symbol: "backward.fill", size: 12) { MediaController.shared.previous() }
                        MediaButton(symbol: np.isPlaying ? "pause.fill" : "play.fill", size: 17) { MediaController.shared.togglePlay() }
                        MediaButton(symbol: "forward.fill", size: 12) { MediaController.shared.next() }
                        if np.duration > 0 { MediaProgress(np: np).padding(.leading, 6) } else { Spacer(minLength: 0) }
                    }
                }
            } else {
                Image(systemName: "music.note").font(.system(size: 18, weight: .semibold)).foregroundStyle(Color.white.opacity(0.35))
                    .frame(width: 58, height: 58)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.07)))
                Text(tr("Nichts wird abgespielt")).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.dim)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 9)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Color.cardFill))
    }
}

/// „Als Nächstes“: nächster Termin und nächste fällige Aufgabe – nebeneinander, wenn die Karte breit ist, sonst untereinander.
struct UpNextCard: View {
    var wide = false
    @ObservedObject var cal = CalendarService.shared
    @ObservedObject var sem = RemindersService.shared

    private var planner: Bool { cal.source == .semesterplaner }

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
        layout {
            Group { event }.frame(maxWidth: .infinity, alignment: .leading)
            if wide { Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 36) }
            Group { task }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Color.cardFill))
    }

    @ViewBuilder private var event: some View {
        if !cal.ready {
            ask(tr("Kalender"), "calendar", .red) { cal.requestAccess() }
        } else if let e = cal.next {
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                row(color: Color(nsColor: e.color), symbol: e.symbol, title: e.title,
                    subtitle: CalendarService.describe(e, now: ctx.date), join: e.joinURL)
            }
            .onTapGesture { CalendarService.openCalendarApp() }
        } else {
            free(tr("Keine Termine"), tr("in den nächsten 36 Stunden"))
        }
    }

    @ViewBuilder private var task: some View {
        if !Prefs.on(Prefs.showReminders) {
            free(tr("Erinnerungen aus"), tr("Einstellungen › Aktivitäten"))
        } else if planner {
            if let t = cal.nextTask {
                TimelineView(.periodic(from: .now, by: 60)) { ctx in
                    row(color: t.due < ctx.date ? .red : Color(nsColor: t.color), symbol: t.symbol, title: t.title,
                        subtitle: CalendarService.describe(t, now: ctx.date) + more(cal.tasks.count), join: nil)
                }
                .onTapGesture { SemesterPlaner.open() }
            } else { free(tr("Nichts fällig"), tr("in den nächsten 7 Tagen")) }
        } else if !sem.authorized {
            ask(tr("Erinnerungen"), "checklist", .blue) { sem.requestAccess() }
        } else if let d = sem.upcoming.first {
            row(color: d.color, symbol: d.flagged ? "flag.fill" : "checklist", title: d.title,
                subtitle: [d.list, RemindersService.relative(d.due)].compactMap { $0 }.joined(separator: " · ") + more(sem.upcoming.count), join: nil)
                .onTapGesture { AppInfo.activate(RemindersService.appBundle) }
        } else {
            free(tr("Nichts fällig"), tr("in den nächsten 14 Tagen"))
        }
    }

    private func more(_ n: Int) -> String { n > 1 ? " · +\(n - 1)" : "" }

    private func ask(_ title: String, _ symbol: String, _ tint: Color, _ action: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: symbol).font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 4)
            PillButton(title: tr("Erlauben"), tint: tint.opacity(0.85), action: action)
        }
    }

    private func free(_ title: String, _ sub: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(.green.opacity(0.9))
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(sub).font(.system(size: 10.5)).foregroundStyle(Color.dim).lineLimit(1)
            }
        }
    }

    private func row(color: Color, symbol: String?, title: String, subtitle: String, join: URL?) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 3, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 9.5)).foregroundStyle(color) }
                    Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
                Text(subtitle).font(.system(size: 10.5)).foregroundStyle(Color.dim).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let join {
                PillButton(title: tr("Beitreten"), symbol: "video.fill", tint: .green, fg: .black) { NSWorkspace.shared.open(join) }
            }
        }
        .contentShape(Rectangle())
        .help(title)
    }
}

struct MediaProgress: View {
    let np: NowPlaying
    @State private var scrub: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let dur = max(np.duration, 1)
            let pos = scrub ?? min(dur, np.position(at: ctx.date))
            HStack(spacing: 7) {
                IslandSlider(value: Binding(get: { pos / dur }, set: { scrub = $0 * dur }), onEnded: {
                    if let s = scrub { MediaController.shared.seek(to: s) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { scrub = nil }
                })
                Text("-" + formatDuration(max(0, dur - pos))).frame(width: 38, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.5))
        }
    }
}

struct MediaButton: View {
    let symbol: String
    var size: CGFloat = 15
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 32, height: 28)
                .background(Circle().fill(Color.white.opacity(hover ? 0.12 : 0)).frame(width: 30, height: 30))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { hover = $0 }
    }
}

struct VolumeRow: View {
    @ObservedObject var vol = VolumeController.shared

    var body: some View {
        HStack(spacing: 9) {
            Button { vol.toggleMute() } label: {
                Image(systemName: vol.muted ? "speaker.slash.fill" : "speaker.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 16)
            }
            .buttonStyle(PressableStyle())
            IslandSlider(value: Binding(get: { vol.muted ? 0 : vol.volume }, set: { vol.setVolume($0) }))
            Image(systemName: "speaker.wave.3.fill").font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.white.opacity(0.65))
    }
}

struct CallCard: View {
    @ObservedObject var calls = CallMonitor.shared

    var body: some View {
        Card {
            HStack(spacing: 10) {
                AppIconView(bundleID: calls.active?.bundleID, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppInfo.humanize(calls.active?.name ?? tr("Anruf"))).font(.system(size: 12.5, weight: .semibold))
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(formatDuration(ctx.date.timeIntervalSince(calls.active?.start ?? ctx.date)))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.green)
                    }
                }
                Spacer(minLength: 0)
                CircleButton(symbol: calls.micMuted ? "mic.slash.fill" : "mic.fill",
                             tint: calls.micMuted ? .orange : Color.white.opacity(0.15), size: 30) { calls.toggleMute() }
                    .help(calls.micMuted ? tr("Mikrofon an") : tr("Stummschalten"))
                CircleButton(symbol: "arrow.up.forward", size: 30) {
                    if let b = calls.active?.bundleID { AppInfo.activate(b) }
                }
                .help(tr("Zur App"))
            }
            .frame(maxHeight: .infinity)
        }
    }
}

/// Kompakter Einstellungen-Knopf in der Kopfzeile (nur Zahnrad, passend zur Pin-Größe → Platz für Tabs rechts der Notch)
struct SettingsPill: View {
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .rotationEffect(.degrees(hover ? 60 : 0))
                .foregroundStyle(hover ? Color.black : Color.white.opacity(0.75))
                .frame(width: 26, height: 22)
                .background(Capsule().fill(hover ? Color.white : Color.white.opacity(0.11)))
                .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
        .help(tr("Einstellungen öffnen"))
    }
}
