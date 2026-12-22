import SwiftUI

/// Schmale Live-Leiste oben im Semester-Planer-Tab, wenn kein eigener Fokus-Tab aktiviert ist.
/// Zeigt laufenden Timer direkt steuerbar oder erlaubt 1-Klick-Start und Wechsel in die Vollansicht.
struct AgendaPomodoroStrip: View {
    @ObservedObject var sp = SemesterPlanerPomodoro.shared
    var onExpand: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            HStack(spacing: 8) {
                if let active = sp.active {
                    let accent = active.accentColor(at: ctx.date)
                    ZStack {
                        ProgressRing(progress: active.progress(at: ctx.date), color: accent, lineWidth: 2.5)
                        Image(systemName: active.isPaused ? "pause.fill" : (active.mode == .pause ? "cup.and.saucer.fill" : "hourglass"))
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(accent)
                    }
                    .frame(width: 22, height: 22)

                    Text(active.categoryName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)

                    Text(active.formattedRemaining(at: ctx.date))
                        .font(.system(size: 12.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(active.isPaused ? accent.opacity(0.7) : accent)

                    if !active.intention.isEmpty {
                        Text("· " + active.intention)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.dim)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    miniButton("+5m") { sp.adjustMinutes(5) }
                        .help(tr("+5 Minuten"))
                    CircleButton(
                        symbol: active.isPaused ? "play.fill" : "pause.fill",
                        tint: accent.opacity(0.24),
                        fg: accent,
                        size: 24
                    ) {
                        sp.togglePause()
                    }
                    .help(active.isPaused ? tr("Fortsetzen") : tr("Pausieren"))

                    CircleButton(
                        symbol: "checkmark",
                        tint: Color.green.opacity(0.22),
                        fg: .green,
                        size: 24
                    ) {
                        sp.finish(switchToNext: active.mode == .focus, autoStartNext: false)
                    }
                    .help(tr("Session abschließen & speichern"))

                    CircleButton(
                        symbol: "arrow.up.left.and.arrow.down.right",
                        tint: Color.white.opacity(0.1),
                        fg: Color.white.opacity(0.75),
                        size: 24,
                        action: onExpand
                    )
                    .help(tr("Fokus-Steuerung öffnen"))
                } else {
                    Circle()
                        .fill(sp.draftColor)
                        .frame(width: 7, height: 7)
                    Text(sp.draftMode == .pause ? tr("Pause") : tr("Fokus"))
                        .font(.system(size: 11, weight: .semibold))
                    // „Pause · Pause“ vermeiden: Bezeichnung nur, wenn sie mehr sagt als der Modus
                    Text((sp.draftMode == .pause || sp.draftLabel == tr("Fokus") ? "" : "· \(sp.draftLabel) ") + "· \(sp.draftMinutes) min")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.dim)
                        .lineLimit(1)

                    if sp.todayFocusSeconds > 0 {
                        Text("· " + tr("Heute \(formatFocusSummaryDuration(sp.todayFocusSeconds))"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.white.opacity(0.45))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    PillButton(title: tr("Start"), symbol: "play.fill", tint: sp.draftColor.opacity(0.9), fg: .black) {
                        sp.startSession()
                    }

                    CircleButton(
                        symbol: "slider.horizontal.3",
                        tint: Color.white.opacity(0.1),
                        fg: Color.white.opacity(0.75),
                        size: 24,
                        action: onExpand
                    )
                    .help(tr("Fokus-Optionen öffnen"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.cardFill))
        }
    }

    private func miniButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.85))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(PressableStyle())
    }
}

/// Vollansicht für den optionalen Fokus-Tab oder den ausgeklappten Fokus-Modus im Semester-Planer-Tab.
struct PomodoroTabView: View {
    @ObservedObject var sp = SemesterPlanerPomodoro.shared
    var onBackToAgenda: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let onBackToAgenda {
                HStack(spacing: 8) {
                    Button(action: onBackToAgenda) {
                        Label(tr("Termine & Fristen"), systemImage: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.8))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(PressableStyle())
                    Spacer()
                    Button { sp.openInApp() } label: {
                        Label(tr("In Semester-Planer öffnen"), systemImage: "arrow.up.forward.app")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.dim)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(alignment: .top, spacing: 12) {
                leftCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                rightCard
                    .frame(width: 224)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private var leftCard: some View {
        if let active = sp.active {
            TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                activeLeftCard(active, now: ctx.date)
            }
        } else {
            idleLeftCard
        }
    }

    private func activeLeftCard(_ active: SemesterPlanerPomodoro.Snapshot, now: Date) -> some View {
        let accent = active.accentColor(at: now)
        return Card(padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        ZStack {
                            ProgressRing(progress: active.progress(at: now), color: accent, lineWidth: 4.5)
                            Image(systemName: active.isPaused ? "pause.fill" : (active.mode == .pause ? "cup.and.saucer.fill" : "hourglass"))
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(accent)
                        }
                        .frame(width: 48, height: 48)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle().fill(accent).frame(width: 7, height: 7)
                                Text(active.categoryName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                                if active.isOvertime(at: now) {
                                    Text(tr("Überzeit"))
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.red.opacity(0.18)))
                                }
                            }
                            Text(active.formattedRemaining(at: now))
                                .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(active.isPaused ? accent.opacity(0.68) : accent)
                            if !active.intention.isEmpty {
                                Text(active.intention)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Color.dim)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 7) {
                        deltaButton("-5m") { sp.adjustMinutes(-5) }
                        deltaButton("+5m") { sp.adjustMinutes(5) }
                        Spacer(minLength: 0)
                        CircleButton(symbol: "xmark", tint: Color.white.opacity(0.12), fg: Color.white.opacity(0.75), size: 30) {
                            sp.discard()
                        }
                        .help(tr("Session verwerfen"))
                        CircleButton(
                            symbol: active.isPaused ? "play.fill" : "pause.fill",
                            tint: accent.opacity(0.25),
                            fg: accent,
                            size: 30
                        ) {
                            sp.togglePause()
                        }
                        .help(active.isPaused ? tr("Fortsetzen") : tr("Pausieren"))
                        PillButton(title: tr("Fertig"), symbol: "checkmark", tint: .green.opacity(0.85), fg: .black) {
                            sp.finish(switchToNext: active.mode == .focus, autoStartNext: false)
                        }
                    }
                }
            }
    }

    private var idleLeftCard: some View {
            Card(padding: 12) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            modePill(tr("Fokus"), active: sp.draftMode == .focus) { sp.draftMode = .focus }
                            modePill(tr("Pause"), active: sp.draftMode == .pause) { sp.draftMode = .pause }
                        }
                        .padding(2)
                        .background(Capsule().fill(Color.white.opacity(0.08)))

                        Spacer(minLength: 0)

                        if onBackToAgenda == nil {
                            Button { sp.openInApp() } label: {
                                Image(systemName: "arrow.up.forward.app")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Color.dim)
                            }
                            .buttonStyle(.plain)
                            .help(tr("Im Semester-Planer öffnen"))
                        }
                    }

                    if sp.draftMode == .focus {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(sp.courses.prefix(8)) { c in
                                    let sel = sp.draftCourseID == c.id
                                    chip(title: c.displayName, color: Color(hex: c.colorHex), selected: sel) {
                                        sp.draftCourseID = c.id
                                    }
                                }
                                ForEach(SemesterPlanerPomodoro.presetCategories, id: \.self) { p in
                                    let sel = sp.draftCourseID == nil && sp.draftPreset == p
                                    chip(title: p, color: Color(hex: "#2E7D5B"), selected: sel) {
                                        sp.draftCourseID = nil
                                        sp.draftPreset = p
                                    }
                                }
                            }
                        }
                    } else {
                        Text(tr("Kurze Pause zum Durchatmen – wird automatisch abgeglichen."))
                            .font(.system(size: 11))
                            .foregroundStyle(Color.dim)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 8) {
                        CircleButton(symbol: "minus", size: 26) { sp.adjustDraftMinutes(-5) }
                        Text("\(sp.draftMinutes) min")
                            .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                            .frame(width: 62)
                        CircleButton(symbol: "plus", size: 26) { sp.adjustDraftMinutes(5) }
                        Spacer(minLength: 0)
                        PillButton(title: tr("Starten"), symbol: "play.fill", tint: sp.draftColor.opacity(0.92), fg: .black) {
                            sp.startSession()
                        }
                    }
                }
            }
    }

    private var rightCard: some View {
        Card(padding: 11) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    SectionLabel(text: tr("Heute"))
                    Spacer()
                    if sp.todayFocusSeconds > 0 {
                        Text(formatFocusSummaryDuration(sp.todayFocusSeconds))
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .foregroundStyle(Color(hex: "#D9583B"))
                    }
                }
                if sp.todaySessions.isEmpty {
                    VStack(spacing: 5) {
                        Image(systemName: "hourglass")
                            .font(.system(size: 16))
                            .foregroundStyle(Color.dim)
                        Text(tr("Heute noch keine Fokus-Session"))
                            .font(.system(size: 11))
                            .foregroundStyle(Color.dim)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(sp.todaySessions.prefix(4)) { s in
                                HStack(spacing: 6) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color(hex: s.colorHex))
                                        .frame(width: 3, height: 22)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(s.label).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                        Text(formatFocusSummaryDuration(s.actualSeconds))
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(Color.dim)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private func modePill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(active ? .black : Color.white.opacity(0.7))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(active ? Color.white : Color.clear))
        }
        .buttonStyle(.plain)
    }

    private func chip(title: String, color: Color, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(title).font(.system(size: 10.5, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? Color.white : Color.white.opacity(0.75))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(selected ? color.opacity(0.32) : Color.white.opacity(0.08)))
        }
        .buttonStyle(PressableStyle())
    }

    private func deltaButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.85))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(PressableStyle())
    }
}
