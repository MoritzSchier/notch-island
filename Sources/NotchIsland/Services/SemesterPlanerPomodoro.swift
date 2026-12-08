import AppKit
import Foundation
import SwiftUI

/// Live-Synchronisation und Steuerung des Pomodoro-/Fokus-Timers aus dem Semester-Planer.
final class SemesterPlanerPomodoro: ObservableObject {
    static let shared = SemesterPlanerPomodoro()

    static let stateNotification = Notification.Name("semesterplaner.pomodoro.state")
    static let controlNotification = Notification.Name("semesterplaner.pomodoro.control")
    static let presetCategories = ["Vorlesung", "Lernen", "Übung", "Zusammenfassen", "Lesen"]

    enum Phase: String, Equatable, Codable {
        case idle, running, paused
    }

    enum Mode: String, Equatable, Codable {
        case focus, pause
    }

    struct CourseSummary: Identifiable, Equatable {
        let id: String
        let name: String
        let short: String
        let colorHex: String

        var displayName: String {
            (!short.isEmpty && name.count > 14) ? short : name
        }
    }

    struct SessionSummary: Identifiable, Equatable {
        let id: String
        let kind: Mode
        let label: String
        let colorHex: String
        let startedAt: Date
        let endedAt: Date
        let actualSeconds: Int
    }

    struct Snapshot: Equatable {
        var sessionID: String
        var phase: Phase
        var mode: Mode
        var area: String
        var courseID: String?
        var categoryLabel: String?
        var intention: String
        var plannedSeconds: Int
        var startedAt: Date?
        var targetEndDate: Date?
        var pausedRemainingSeconds: Int?
        var accumulatedSeconds: Int
        var lastResumeDate: Date?
        var updatedAt: Date
        var categoryName: String
        var colorHex: String

        var isActive: Bool { phase != .idle }
        var isPaused: Bool { phase == .paused }

        func remainingSeconds(at now: Date = Date()) -> Int {
            switch phase {
            case .idle:
                return plannedSeconds
            case .running:
                guard let end = targetEndDate else { return plannedSeconds }
                return Int(ceil(end.timeIntervalSince(now)))
            case .paused:
                return pausedRemainingSeconds ?? plannedSeconds
            }
        }

        func isOvertime(at now: Date = Date()) -> Bool {
            isActive && remainingSeconds(at: now) <= 0
        }

        /// Verbleibender Fortschritt (1 → 0) für ProgressRing in der Notch.
        func progress(at now: Date = Date()) -> Double {
            guard plannedSeconds > 0 else { return 0 }
            let rem = remainingSeconds(at: now)
            if rem <= 0 { return 0 }
            return min(1, max(0, Double(rem) / Double(plannedSeconds)))
        }

        func formattedRemaining(at now: Date = Date()) -> String {
            Self.formatTimer(remainingSeconds: remainingSeconds(at: now))
        }

        func accentColor(at now: Date = Date()) -> Color {
            if isOvertime(at: now) { return .red }
            if mode == .pause { return Color(hex: "#00A8B5") }
            return Color(hex: colorHex)
        }

        static func formatTimer(remainingSeconds secs: Int) -> String {
            let neg = secs < 0
            let absS = abs(secs)
            let h = absS / 3600
            let m = (absS % 3600) / 60
            let s = absS % 60
            let core = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
            return neg ? "+\(core)" : core
        }
    }

    struct ParsedData: Equatable {
        var active: Snapshot?
        var courses: [CourseSummary]
        var todaySessions: [SessionSummary]
        var todayFocusSeconds: Int
        var todaySessionCount: Int
    }

    @Published private(set) var active: Snapshot?
    @Published private(set) var courses: [CourseSummary] = []
    @Published private(set) var todaySessions: [SessionSummary] = []
    @Published private(set) var todayFocusSeconds: Int = 0
    @Published private(set) var todaySessionCount: Int = 0

    // Voreinstellung für Schnellstart direkt aus der Notch
    @Published var draftMode: Mode = .focus {
        didSet { UserDefaults.standard.set(draftMode.rawValue, forKey: "sp.pomodoro.mode") }
    }
    @Published var draftFocusMinutes: Int = 45 {
        didSet {
            let c = min(120, max(5, draftFocusMinutes))
            if c != draftFocusMinutes { draftFocusMinutes = c; return }
            UserDefaults.standard.set(c, forKey: "sp.pomodoro.focusMinutes")
        }
    }
    @Published var draftBreakMinutes: Int = 5 {
        didSet {
            let c = min(60, max(5, draftBreakMinutes))
            if c != draftBreakMinutes { draftBreakMinutes = c; return }
            UserDefaults.standard.set(c, forKey: "sp.pomodoro.breakMinutes")
        }
    }
    @Published var draftCourseID: String? {
        didSet {
            if let draftCourseID { UserDefaults.standard.set(draftCourseID, forKey: "sp.pomodoro.courseID") }
            else { UserDefaults.standard.removeObject(forKey: "sp.pomodoro.courseID") }
        }
    }
    @Published var draftPreset: String = "Vorlesung" {
        didSet { UserDefaults.standard.set(draftPreset, forKey: "sp.pomodoro.preset") }
    }

    var isActive: Bool { active != nil }

    var draftMinutes: Int {
        draftMode == .focus ? draftFocusMinutes : draftBreakMinutes
    }

    var draftLabel: String {
        if draftMode == .pause { return tr("Pause") }
        if let cid = draftCourseID, let c = courses.first(where: { $0.id == cid }) {
            return c.displayName
        }
        return draftPreset.isEmpty ? "Uni" : draftPreset
    }

    var draftColor: Color {
        if draftMode == .pause { return Color(hex: "#00A8B5") }
        if let cid = draftCourseID, let c = courses.first(where: { $0.id == cid }) {
            return Color(hex: c.colorHex)
        }
        return Color(hex: "#2E7D5B")
    }

    private var timer: Timer?
    private var lastStamp: Date?
    private var notifiedOvertimeSessionIDs: Set<String> = []

    init() {
        let d = UserDefaults.standard
        if let m = d.string(forKey: "sp.pomodoro.mode").flatMap(Mode.init(rawValue:)) { draftMode = m }
        let fm = d.integer(forKey: "sp.pomodoro.focusMinutes")
        if fm >= 5 && fm <= 120 { draftFocusMinutes = fm }
        let bm = d.integer(forKey: "sp.pomodoro.breakMinutes")
        if bm >= 5 && bm <= 60 { draftBreakMinutes = bm }
        draftCourseID = d.string(forKey: "sp.pomodoro.courseID")
        if let p = d.string(forKey: "sp.pomodoro.preset"), !p.isEmpty { draftPreset = p }
    }

    func start() {
        reloadFromDisk(force: true)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleBridgeState(_:)),
            name: Self.stateNotification,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        timer?.invalidate()
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func handleBridgeState(_ note: Notification) {
        guard let json = note.object as? String,
              let parsed = Self.parseNotificationJSON(json) else { return }
        DispatchQueue.main.async {
            let next = (parsed.snapshot?.isActive == true) ? parsed.snapshot : nil
            if next != self.active { self.active = next }
            if parsed.todayFocusSeconds != self.todayFocusSeconds { self.todayFocusSeconds = parsed.todayFocusSeconds }
            if parsed.todaySessionCount != self.todaySessionCount { self.todaySessionCount = parsed.todaySessionCount }
            self.checkOvertimeNotification(now: Date())
        }
    }

    private func tick() {
        reloadFromDisk(force: false)
        checkOvertimeNotification(now: Date())
    }

    func reloadFromDisk(force: Bool = false) {
        guard FileManager.default.fileExists(atPath: SemesterPlaner.dataFile.path) else {
            if active != nil { active = nil }
            return
        }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: SemesterPlaner.dataFile.path)[.modificationDate]) as? Date
        if !force, stamp == lastStamp, stamp != nil { return }
        lastStamp = stamp

        DispatchQueue.global(qos: .utility).async {
            guard let raw = try? Data(contentsOf: SemesterPlaner.dataFile),
                  let parsed = Self.parseDataJSON(raw) else { return }
            DispatchQueue.main.async {
                if parsed.active != self.active { self.active = parsed.active }
                if parsed.courses != self.courses { self.courses = parsed.courses }
                if parsed.todaySessions != self.todaySessions { self.todaySessions = parsed.todaySessions }
                if parsed.todayFocusSeconds != self.todayFocusSeconds { self.todayFocusSeconds = parsed.todayFocusSeconds }
                if parsed.todaySessionCount != self.todaySessionCount { self.todaySessionCount = parsed.todaySessionCount }
                // Bereinige veraltete Course-ID, falls Fach gelöscht/archiviert wurde
                if let cid = self.draftCourseID, !parsed.courses.contains(where: { $0.id == cid }) {
                    self.draftCourseID = nil
                }
                self.checkOvertimeNotification(now: Date())
            }
        }
    }

    private func checkOvertimeNotification(now: Date) {
        guard let snap = active, snap.phase == .running, snap.remainingSeconds(at: now) <= 0 else { return }
        guard !notifiedOvertimeSessionIDs.contains(snap.sessionID) else { return }
        notifiedOvertimeSessionIDs.insert(snap.sessionID)
        // Nur benachrichtigen, wenn Notch Island den Pomodoro auch anzeigt
        guard Prefs.on(Prefs.showPomodoro) else { return }
        let isPause = snap.mode == .pause
        IslandModel.shared.show(Toast(
            symbol: isPause ? "cup.and.saucer.fill" : "hourglass.bottomhalf.filled",
            tint: snap.accentColor(at: now),
            title: isPause ? tr("Pausenzeit beendet") : tr("Fokus-Zeit erreicht"),
            subtitle: snap.categoryName,
            buttons: [
                ToastButton(title: tr("+5 Min"), tint: Color.white.opacity(0.18)) { [weak self] in
                    self?.adjustMinutes(5)
                },
                ToastButton(title: isPause ? tr("Beenden") : tr("Beenden & Pause"), tint: Color(hex: snap.colorHex)) { [weak self] in
                    self?.finish(switchToNext: !isPause, autoStartNext: false)
                },
            ],
            duration: 18
        ))
    }

    // MARK: - Zwei-Wege-Steuerung

    func adjustDraftMinutes(_ delta: Int) {
        if draftMode == .focus {
            draftFocusMinutes = min(120, max(5, draftFocusMinutes + delta))
        } else {
            draftBreakMinutes = min(60, max(5, draftBreakMinutes + delta))
        }
    }

    func startSession() {
        let now = Date()
        let secs = draftMinutes * 60
        let catName = draftLabel
        let colorHex: String
        if draftMode == .pause {
            colorHex = "#00A8B5"
        } else if let cid = draftCourseID, let c = courses.first(where: { $0.id == cid }) {
            colorHex = c.colorHex
        } else {
            colorHex = "#2E7D5B"
        }
        active = Snapshot(
            sessionID: UUID().uuidString,
            phase: .running,
            mode: draftMode,
            area: "uni",
            courseID: draftMode == .focus ? draftCourseID : nil,
            categoryLabel: draftMode == .focus && draftCourseID == nil ? draftPreset : nil,
            intention: "",
            plannedSeconds: secs,
            startedAt: now,
            targetEndDate: now.addingTimeInterval(Double(secs)),
            pausedRemainingSeconds: nil,
            accumulatedSeconds: 0,
            lastResumeDate: now,
            updatedAt: now,
            categoryName: catName,
            colorHex: colorHex
        )
        sendCommand(
            action: "start",
            mode: draftMode.rawValue,
            minutes: draftMinutes,
            courseID: draftMode == .focus ? draftCourseID : nil,
            category: draftMode == .focus && draftCourseID == nil ? draftPreset : nil,
            area: "uni"
        )
        haptic()
    }

    func togglePause() {
        guard var snap = active else {
            startSession()
            return
        }
        let now = Date()
        if snap.phase == .running {
            snap.pausedRemainingSeconds = snap.remainingSeconds(at: now)
            snap.accumulatedSeconds += snap.lastResumeDate.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
            snap.lastResumeDate = nil
            snap.targetEndDate = nil
            snap.phase = .paused
        } else if snap.phase == .paused {
            let rem = snap.pausedRemainingSeconds ?? snap.plannedSeconds
            snap.lastResumeDate = now
            snap.targetEndDate = now.addingTimeInterval(Double(rem))
            snap.pausedRemainingSeconds = nil
            snap.phase = .running
        }
        snap.updatedAt = now
        active = snap
        sendCommand(action: "togglePause")
        haptic()
    }

    func adjustMinutes(_ delta: Int) {
        guard var snap = active else {
            adjustDraftMinutes(delta)
            return
        }
        let now = Date()
        let currentRem = snap.remainingSeconds(at: now)
        let deltaSec = delta * 60
        let nextRem: Int
        if currentRem <= 0 {
            guard delta > 0 else { return }
            nextRem = min(180 * 60, deltaSec)
            snap.plannedSeconds = max(60, snap.plannedSeconds + (nextRem - currentRem))
            notifiedOvertimeSessionIDs.remove(snap.sessionID)
        } else {
            nextRem = max(60, min(180 * 60, currentRem + deltaSec))
            snap.plannedSeconds = max(60, snap.plannedSeconds + (nextRem - currentRem))
        }
        if snap.phase == .running {
            snap.targetEndDate = now.addingTimeInterval(Double(nextRem))
        } else {
            snap.pausedRemainingSeconds = nextRem
        }
        snap.updatedAt = now
        active = snap
        sendCommand(action: "adjustMinutes", delta: delta)
        haptic()
    }

    func finish(switchToNext: Bool = false, autoStartNext: Bool = false) {
        active = nil
        if switchToNext {
            draftMode = (draftMode == .focus) ? .pause : .focus
        }
        sendCommand(action: "finish", switchToNext: switchToNext, autoStartNext: autoStartNext)
        haptic()
    }

    func discard() {
        active = nil
        sendCommand(action: "discard")
        haptic()
    }

    func openInApp() {
        if isPlannerRunning {
            sendCommand(action: "openFocus")
        } else if let url = URL(string: "semesterplaner://fokus?aktion=openFocus") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.open(url, configuration: cfg)
        } else {
            SemesterPlaner.open()
        }
    }

    private var isPlannerRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.hasSuffix(".semesterplaner") == true
        }
    }

    private struct CommandPayload: Codable {
        var action: String
        var mode: String?
        var minutes: Int?
        var delta: Int?
        var courseID: String?
        var category: String?
        var area: String?
        var switchToNext: Bool?
        var autoStartNext: Bool?
    }

    private func sendCommand(
        action: String,
        mode: String? = nil,
        minutes: Int? = nil,
        delta: Int? = nil,
        courseID: String? = nil,
        category: String? = nil,
        area: String? = nil,
        switchToNext: Bool? = nil,
        autoStartNext: Bool? = nil
    ) {
        if isPlannerRunning {
            let cmd = CommandPayload(
                action: action,
                mode: mode,
                minutes: minutes,
                delta: delta,
                courseID: courseID,
                category: category,
                area: area,
                switchToNext: switchToNext,
                autoStartNext: autoStartNext
            )
            guard let data = try? JSONEncoder().encode(cmd),
                  let json = String(data: data, encoding: .utf8) else { return }
            DistributedNotificationCenter.default().postNotificationName(
                Self.controlNotification,
                object: json,
                userInfo: nil,
                deliverImmediately: true
            )
            return
        }

        // App läuft noch nicht: per Deep-Link im Hintergrund starten (ohne Fenster-Fokus-Klau)
        var comps = URLComponents()
        comps.scheme = "semesterplaner"
        comps.host = "fokus"
        var q = [URLQueryItem(name: "aktion", value: action)]
        if let mode { q.append(.init(name: "modus", value: mode)) }
        if let minutes { q.append(.init(name: "minuten", value: "\(minutes)")) }
        if let delta { q.append(.init(name: "delta", value: "\(delta)")) }
        if let courseID { q.append(.init(name: "fach", value: courseID)) }
        if let category { q.append(.init(name: "kategorie", value: category)) }
        if let area { q.append(.init(name: "bereich", value: area)) }
        if let switchToNext { q.append(.init(name: "weiter", value: switchToNext ? "1" : "0")) }
        if let autoStartNext { q.append(.init(name: "autoStart", value: autoStartNext ? "1" : "0")) }
        comps.queryItems = q
        guard let url = comps.url else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.open(url, configuration: cfg)
    }

    // MARK: - Testbare JSON-Parser

    private struct RawFile: Decodable {
        var courses: [RawCourse]?
        var focusSessions: [RawFocusSession]?
        var activeTimer: RawActiveTimer?
    }

    private struct RawCourse: Decodable {
        var id: String
        var name: String
        var short: String?
        var colorHex: String?
        var archived: Bool?
    }

    private struct RawFocusSession: Decodable {
        var id: String
        var kind: String?
        var area: String?
        var courseID: String?
        var categoryLabel: String?
        var startedAt: Date
        var endedAt: Date
        var actualSeconds: Int
    }

    private struct RawActiveTimer: Decodable {
        var sessionID: String
        var phase: String
        var mode: String?
        var area: String?
        var courseID: String?
        var categoryLabel: String?
        var intention: String?
        var plannedSeconds: Int?
        var startedAt: Date?
        var targetEndDate: Date?
        var pausedRemainingSeconds: Int?
        var accumulatedSeconds: Int?
        var lastResumeDate: Date?
        var updatedAt: Date?
    }

    private struct RawBridgeState: Decodable {
        var activeTimer: RawActiveTimer
        var categoryName: String
        var colorHex: String
        var todayFocusSeconds: Int
        var todaySessionCount: Int
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        let plain = ISO8601DateFormatter()
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            if let date = plain.date(from: s) ?? frac.date(from: s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "Datum: \(s)"))
        }
        return d
    }

    private static func areaLabel(_ area: String?) -> String {
        switch area {
        case "privat": return "Privat"
        case "job": return "Job"
        case "bewerbung": return "Bewerbung"
        default: return "Uni"
        }
    }

    private static func areaHex(_ area: String?) -> String {
        switch area {
        case "privat": return "#2BB673"
        case "job": return "#C0841A"
        case "bewerbung": return "#9B59B6"
        default: return "#4F7CFF"
        }
    }

    private static func resolveCategory(
        mode: Mode,
        area: String,
        courseID: String?,
        categoryLabel: String?,
        coursesByID: [String: RawCourse]
    ) -> (name: String, colorHex: String) {
        if mode == .pause { return (tr("Pause"), "#00A8B5") }
        if let cid = courseID, let c = coursesByID[cid] {
            return (c.name, c.colorHex ?? areaHex(area))
        }
        let custom = categoryLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !custom.isEmpty {
            return (custom, area == "uni" ? "#2E7D5B" : areaHex(area))
        }
        return (areaLabel(area), areaHex(area))
    }

    static func parseDataJSON(_ data: Data, now: Date = Date(), calendar: Calendar = .current) -> ParsedData? {
        guard let raw = try? decoder().decode(RawFile.self, from: data) else { return nil }
        let allCourses = raw.courses ?? []
        let coursesByID = Dictionary(allCourses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let courses: [CourseSummary] = allCourses
            .filter { $0.archived != true }
            .map { CourseSummary(id: $0.id, name: $0.name, short: $0.short ?? "", colorHex: $0.colorHex ?? "#4F7CFF") }

        var activeSnapshot: Snapshot? = nil
        if let t = raw.activeTimer, let phase = Phase(rawValue: t.phase), phase != .idle {
            let mode = Mode(rawValue: t.mode ?? "focus") ?? .focus
            let area = t.area ?? "uni"
            let resolved = resolveCategory(
                mode: mode,
                area: area,
                courseID: t.courseID,
                categoryLabel: t.categoryLabel,
                coursesByID: coursesByID
            )
            activeSnapshot = Snapshot(
                sessionID: t.sessionID,
                phase: phase,
                mode: mode,
                area: area,
                courseID: t.courseID,
                categoryLabel: t.categoryLabel,
                intention: t.intention ?? "",
                plannedSeconds: max(60, t.plannedSeconds ?? 2700),
                startedAt: t.startedAt,
                targetEndDate: t.targetEndDate,
                pausedRemainingSeconds: t.pausedRemainingSeconds,
                accumulatedSeconds: max(0, t.accumulatedSeconds ?? 0),
                lastResumeDate: t.lastResumeDate,
                updatedAt: t.updatedAt ?? now,
                categoryName: resolved.name,
                colorHex: resolved.colorHex
            )
        }

        let todayFocus = (raw.focusSessions ?? [])
            .filter { ($0.kind ?? "focus") == "focus" && calendar.isDate($0.startedAt, inSameDayAs: now) }
            .sorted { $0.endedAt > $1.endedAt }

        let summaries: [SessionSummary] = todayFocus.map { s in
            let mode = Mode(rawValue: s.kind ?? "focus") ?? .focus
            let area = s.area ?? "uni"
            let resolved = resolveCategory(
                mode: mode,
                area: area,
                courseID: s.courseID,
                categoryLabel: s.categoryLabel,
                coursesByID: coursesByID
            )
            return SessionSummary(
                id: s.id,
                kind: mode,
                label: resolved.name,
                colorHex: resolved.colorHex,
                startedAt: s.startedAt,
                endedAt: s.endedAt,
                actualSeconds: max(0, s.actualSeconds)
            )
        }

        return ParsedData(
            active: activeSnapshot,
            courses: courses,
            todaySessions: summaries,
            todayFocusSeconds: summaries.reduce(0) { $0 + $1.actualSeconds },
            todaySessionCount: summaries.count
        )
    }

    static func parseNotificationJSON(_ json: String) -> (snapshot: Snapshot?, todayFocusSeconds: Int, todaySessionCount: Int)? {
        guard let data = json.data(using: .utf8),
              let msg = try? decoder().decode(RawBridgeState.self, from: data) else { return nil }
        let t = msg.activeTimer
        let phase = Phase(rawValue: t.phase) ?? .idle
        let mode = Mode(rawValue: t.mode ?? "focus") ?? .focus
        let snap: Snapshot?
        if phase == .idle {
            snap = nil
        } else {
            snap = Snapshot(
                sessionID: t.sessionID,
                phase: phase,
                mode: mode,
                area: t.area ?? "uni",
                courseID: t.courseID,
                categoryLabel: t.categoryLabel,
                intention: t.intention ?? "",
                plannedSeconds: max(60, t.plannedSeconds ?? 2700),
                startedAt: t.startedAt,
                targetEndDate: t.targetEndDate,
                pausedRemainingSeconds: t.pausedRemainingSeconds,
                accumulatedSeconds: max(0, t.accumulatedSeconds ?? 0),
                lastResumeDate: t.lastResumeDate,
                updatedAt: t.updatedAt ?? Date(),
                categoryName: msg.categoryName,
                colorHex: msg.colorHex
            )
        }
        return (snap, max(0, msg.todayFocusSeconds), max(0, msg.todaySessionCount))
    }
}

func formatFocusSummaryDuration(_ seconds: Int) -> String {
    let mins = max(0, Int((Double(seconds) / 60.0).rounded()))
    if mins < 60 { return "\(mins) min" }
    let h = mins / 60
    let m = mins % 60
    return m == 0 ? "\(h) h" : "\(h) h \(m) m"
}
