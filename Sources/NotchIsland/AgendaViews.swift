import SwiftUI
import AppKit

/// Tab „Kalender“ bzw. „Semester-Planer“ (je nach gewählter Quelle):
/// links die Termine der nächsten 7 Tage nach Tagen, rechts fällige Erinnerungen bzw. Fristen & Todos.
struct AgendaTabView: View {
    @ObservedObject var cal = CalendarService.shared
    @ObservedObject var reminders = RemindersService.shared
    @ObservedObject var model = IslandModel.shared
    @AppStorage(Opt.agendaPomodoroBar) private var showPomodoroBar = true
    @State private var showFullPomodoro = false

    private var planner: Bool { cal.source == .semesterplaner }
    private var showEmbeddedPomodoro: Bool { planner && showPomodoroBar && !model.isVisible(.pomodoro) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showEmbeddedPomodoro && showFullPomodoro {
                PomodoroTabView(onBackToAgenda: {
                    withAnimation(.easeInOut(duration: 0.16)) { showFullPomodoro = false }
                })
            } else {
                if showEmbeddedPomodoro {
                    AgendaPomodoroStrip {
                        withAnimation(.easeInOut(duration: 0.16)) { showFullPomodoro = true }
                    }
                }
                agendaColumns
            }
        }
        .onChange(of: model.isExpanded) { _, expanded in
            if !expanded { showFullPomodoro = false }
        }
    }

    /// So hoch wie der Inhalt, höchstens fünf Zeilen – der Rest scrollt
    static var height: CGFloat {
        let cal = CalendarService.shared
        let days = Set(cal.agenda.map { Calendar.current.startOfDay(for: $0.start) }).count
        let left = CGFloat(cal.agenda.count) * 34 + CGFloat(days) * 20
        let tasks = cal.source == .semesterplaner ? cal.tasks.count : RemindersService.shared.upcoming.count
        let list = min(184, max(104, max(left, CGFloat(tasks) * 34) + 42))
        let strip = cal.source == .semesterplaner && Opt.on(Opt.agendaPomodoroBar) && !IslandModel.shared.isVisible(.pomodoro)
        return strip ? max(152, 38 + Theme.gap + list) : list
    }

    private var agendaColumns: some View {
        HStack(alignment: .top, spacing: Theme.gap) {
            Card(padding: 9) {
                VStack(alignment: .leading, spacing: 6) {
                    header(planner ? tr("Termine & Vorlesungen") : tr("Termine"), symbol: planner ? "graduationcap.fill" : "calendar") {
                        CalendarService.openCalendarApp()
                    }
                    if !cal.ready {
                        Spacer(minLength: 0)
                        HStack {
                            Text(tr("Kalender-Zugriff fehlt")).font(.system(size: 11.5)).foregroundStyle(Color.dim)
                            Spacer()
                            PillButton(title: tr("Erlauben"), tint: .red.opacity(0.85)) { cal.requestAccess() }
                        }
                        Spacer(minLength: 0)
                    } else if cal.agenda.isEmpty {
                        empty(tr("Keine Termine in den nächsten 7 Tagen"), symbol: "calendar.badge.checkmark")
                    } else {
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(days, id: \.day) { group in
                                    Text(Self.dayTitle(group.day))
                                        .font(.system(size: 9.5, weight: .bold)).tracking(0.4)
                                        .foregroundStyle(Calendar.current.isDateInToday(group.day) ? Color.red.opacity(0.9) : Color.white.opacity(0.42))
                                        .padding(.top, group.day == days.first?.day ? 0 : 5)
                                    ForEach(group.events) { e in EventRow(event: e) }
                                }
                            }
                            .padding(.bottom, 10)
                        }
                        .fadingBottom()
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity)

            Card(padding: 9) {
                VStack(alignment: .leading, spacing: 6) {
                    if planner {
                        header(tr("Fristen & Todos"), symbol: "flag.fill") { SemesterPlaner.open() }
                        if cal.tasks.isEmpty {
                            empty(tr("Nichts fällig"), symbol: "checkmark.seal.fill")
                        } else {
                            ScrollView(.vertical, showsIndicators: false) {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(cal.tasks) { t in TaskRow(task: t) }
                                }
                                .padding(.bottom, 10)
                            }
                            .fadingBottom()
                        }
                    } else {
                        header(tr("Erinnerungen"), symbol: "checklist") { AppInfo.activate(RemindersService.appBundle) }
                        if !reminders.authorized {
                            Spacer(minLength: 0)
                            HStack {
                                Text(tr("Zugriff fehlt")).font(.system(size: 11.5)).foregroundStyle(Color.dim)
                                Spacer()
                                PillButton(title: tr("Erlauben"), tint: .blue.opacity(0.85)) { reminders.requestAccess() }
                            }
                            Spacer(minLength: 0)
                        } else if reminders.upcoming.isEmpty {
                            empty(tr("Nichts fällig"), symbol: "checkmark.seal.fill")
                        } else {
                            ScrollView(.vertical, showsIndicators: false) {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(reminders.upcoming) { d in
                                        Row(color: d.color, symbol: d.flagged ? "flag.fill" : "circle",
                                            title: d.title,
                                            subtitle: [d.list, RemindersService.relative(d.due)].compactMap { $0 }.joined(separator: " · "))
                                            .onTapGesture { AppInfo.activate(RemindersService.appBundle) }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: 280)
        }
    }

    private struct DayGroup { let day: Date; let events: [CalendarService.AgendaEvent] }

    private var days: [DayGroup] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var out: [Date: [CalendarService.AgendaEvent]] = [:]
        for e in self.cal.agenda {
            // laufende/ganztägige Termine von gestern zählen für heute
            let d = max(today, cal.startOfDay(for: e.start))
            out[d, default: []].append(e)
        }
        return out.keys.sorted().map { DayGroup(day: $0, events: out[$0] ?? []) }
    }

    static func dayTitle(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return tr("Heute").uppercased() }
        if cal.isDateInTomorrow(d) { return tr("Morgen").uppercased() }
        let df = DateFormatter()
        df.locale = Loc.locale
        df.setLocalizedDateFormatFromTemplate("EEEE d. MMMM")
        return df.string(from: d).uppercased()
    }

    private func header(_ title: String, symbol: String, open: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.dim)
            Text(title).font(.system(size: 12, weight: .semibold))
            Spacer()
            Button(action: open) {
                Image(systemName: "arrow.up.forward.app").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.dim)
            }
            .buttonStyle(.plain)
            .help(tr("App öffnen"))
        }
    }

    private func empty(_ text: String, symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(.green)
            Text(text).font(.system(size: 11.5)).foregroundStyle(Color.dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Row: View {
    let color: Color
    let symbol: String?
    let title: String
    let subtitle: String
    var trailing: AnyView? = nil
    @State private var hover = false

    var body: some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 3, height: 26)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(color) }
                    Text(title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                }
                Text(subtitle).font(.system(size: 10)).foregroundStyle(Color.dim).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let trailing { trailing }
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

private struct EventRow: View {
    let event: CalendarService.AgendaEvent

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            let running = !event.allDay && event.start <= ctx.date
            Row(color: Color(nsColor: event.color), symbol: event.symbol, title: event.title,
                subtitle: [time, event.location ?? event.tag].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                trailing: event.joinURL.map { url in
                    AnyView(CircleButton(symbol: "video.fill", tint: .green, size: 22) { NSWorkspace.shared.open(url) }
                        .help(tr("Beitreten")))
                })
                .overlay {
                    if running {
                        RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.red.opacity(0.45), lineWidth: 1)
                    }
                }
        }
        .onTapGesture { CalendarService.openCalendarApp() }
    }

    private var time: String {
        if event.allDay { return tr("ganztägig") }
        let tf = DateFormatter()
        tf.locale = Loc.locale
        tf.dateFormat = "HH:mm"
        return tf.string(from: event.start) + "–" + tf.string(from: event.end)
    }
}

private struct TaskRow: View {
    let task: CalendarService.AgendaTask

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            Row(color: task.due < ctx.date ? .red : Color(nsColor: task.color), symbol: task.symbol,
                title: task.title, subtitle: CalendarService.describe(task, now: ctx.date))
        }
        .onTapGesture { SemesterPlaner.open() }
    }
}
