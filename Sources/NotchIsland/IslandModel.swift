import SwiftUI
import Combine

// MARK: - Datentypen

enum ActivityKind: String, Equatable, CaseIterable {
    case permission, ringing, call, timer, pomodoro, claude, sessions, gemini, geminiSessions, media, meeting, download, camera, mic

    var tab: IslandTab {
        switch self {
        case .timer: return .timer
        case .pomodoro: return Self.pomodoroTab(standaloneVisible: IslandModel.shared.isVisible(.pomodoro))
        case .claude, .permission, .sessions: return .claude
        case .gemini, .geminiSessions: return .gemini
        case .camera, .mic: return .widgets
        default: return .home
        }
    }

    static func pomodoroTab(standaloneVisible: Bool) -> IslandTab {
        standaloneVisible ? .pomodoro : .agenda
    }
}

enum IslandTab: String, CaseIterable, Identifiable {
    case home, agenda, shelf, mirror, timer, pomodoro, claude, gemini, web, colors, audio, widgets
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .agenda: return CalendarService.shared.source == .semesterplaner ? "graduationcap.fill" : "calendar"
        case .shelf: return "tray.full.fill"
        case .timer: return "timer"
        case .pomodoro: return "hourglass"
        case .claude: return "sparkle"
        case .gemini: return "sparkles"
        case .web: return "globe"
        case .colors: return "eyedropper.halffull"
        case .mirror: return "person.crop.square"
        case .audio: return "hifispeaker.fill"
        case .widgets: return "square.grid.2x2.fill"
        }
    }
    /// Kurzer Name für die Tab-Leiste
    var shortTitle: String {
        switch self {
        case .agenda: return CalendarService.shared.source == .semesterplaner ? tr("Planer") : tr("Kalender")
        case .web: return tr("Web")
        default: return title
        }
    }
    var title: String {
        switch self {
        case .home: return tr("Start")
        case .agenda: return CalendarService.shared.source == .semesterplaner ? tr("Semester-Planer") : tr("Kalender")
        case .shelf: return tr("Ablage")
        case .timer: return tr("Timer")
        case .pomodoro: return tr("Fokus")
        case .claude: return tr("Claude")
        case .gemini: return tr("Gemini")
        case .web: return tr("Websites")
        case .colors: return tr("Farben")
        case .mirror: return tr("Spiegel")
        case .audio: return tr("Audio")
        case .widgets: return tr("Widgets")
        }
    }
}

enum WidgetTab: String, CaseIterable, Identifiable {
    case system = "System", clipboard = "Zwischenablage", note = "Notiz"
    var id: String { rawValue }
    var title: String { tr(LocString(stringLiteral: rawValue)) }
    var icon: String {
        switch self {
        case .system: return "gauge.with.dots.needle.33percent"
        case .clipboard: return "doc.on.clipboard"
        case .note: return "note.text"
        }
    }
}

struct ToastButton {
    let title: String
    let tint: Color
    let action: () -> Void
}

enum ToastTrailing {
    case none
    case text(String)
    case battery(Double, charging: Bool)
    case check
    case ring(Double)
    case usage([ClaudeUsage.Window])
}

/// Mitteilung im iPhone-Stil (Absender, erste Zeilen, gestapelt pro App)
struct MessageInfo {
    var bundleID: String?
    var appName: String
    var sender: String
    var text: String
    var count: Int = 1
    var date = Date()
}

struct Toast: Identifiable, Equatable {
    var id = UUID()
    var symbol: String = "bell.fill"
    var image: NSImage? = nil
    var tint: Color = .white
    var title: String
    var subtitle: String? = nil
    var trailing: ToastTrailing = .none
    var buttons: [ToastButton] = []
    var duration: TimeInterval = 3.5
    var onTap: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    /// Ergebnis-Datei: wird als ziehbares Dokument gezeigt
    var file: URL? = nil
    var message: MessageInfo? = nil

    let createdAt = Date()

    var large: Bool { !buttons.isEmpty || file != nil }
    /// Bleibt unter dem Mauszeiger stehen, statt die Insel aufzuklappen
    var staysOnHover: Bool { file != nil || !buttons.isEmpty || message != nil }
    static func == (a: Toast, b: Toast) -> Bool {
        a.id == b.id && a.title == b.title && a.subtitle == b.subtitle && a.message?.count == b.message?.count
    }
}

enum HUDKind: Equatable {
    case volume(Double, muted: Bool)
    case brightness(Double)
}

enum Presentation: Equatable {
    case idle
    case compact(ActivityKind)
    case toast(Toast)
    case hud(HUDKind)
    case expanded

    /// Große Formen (aufgeklappt, Hinweis, Anfrage) bekommen einen feinen Rand
    var isLarge: Bool {
        switch self {
        case .expanded, .toast, .compact(.permission), .compact(.ringing): return true
        default: return false
        }
    }
}

// MARK: - Modell

final class IslandModel: ObservableObject {
    static let shared = IslandModel()

    @Published private(set) var presentation: Presentation = .idle
    @Published var tab: IslandTab = .home
    @Published var widgetTab: WidgetTab = .system
    @Published private(set) var isExpanded = false
    @Published private(set) var dropMode = false
    @Published private(set) var toast: Toast?
    @Published private(set) var hud: HUDKind?
    @Published private(set) var activities: [ActivityKind] = []
    /// Vom Nutzer per Stecknadel fixiert
    @Published var pinned = false
    /// Vorübergehendes Offenhalten (Teilen-Menü, Texteingabe …) – läuft spätestens nach `max` Sekunden ab
    @Published private(set) var holds: Set<String> = []
    var isHeld: Bool { pinned || !holds.isEmpty }

    private var holdWork: [String: DispatchWorkItem] = [:]

    func hold(_ reason: String, max: TimeInterval = 60) {
        if !holds.contains(reason) { holds.insert(reason) }
        holdWork[reason]?.cancel()   // sonst beendet die Uhr eines früheren Aufrufs den neuen zu früh
        let w = DispatchWorkItem { [weak self] in self?.release(reason) }
        holdWork[reason] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max, execute: w)
    }

    func release(_ reason: String) {
        holdWork.removeValue(forKey: reason)?.cancel()
        guard holds.remove(reason) != nil else { return }
        if !isHeld && !hovering && isExpanded && !dropMode { collapse() }
    }
    @Published private(set) var hovering = false
    @Published var notchSize = CGSize(width: 185, height: 32)
    @Published var hasNotch = true
    /// Breite des aktuellen Bildschirms – die Insel wird nie breiter (kleine Displays, große Skalierung)
    @Published var screenWidth: CGFloat = 1440

    weak var hostView: NSView?
    @Published var draggingTab: IslandTab?
    /// Dateien, die gerade auf die Notch gezogen werden (für passende Konvertier-Vorschläge)
    @Published var dragURLs: [URL] = []
    static let defaultRightTabs: Set<IslandTab> = [.colors, .audio, .widgets]

    @Published private(set) var tabOrder: [IslandTab] = {
        let saved = (UserDefaults.standard.stringArray(forKey: "tabOrder") ?? []).compactMap(IslandTab.init(rawValue:))
        var merged = saved
        for t in IslandTab.allCases where !merged.contains(t) {
            if t == .gemini, let ci = merged.firstIndex(of: .claude) {
                merged.insert(.gemini, at: ci + 1)
            } else if t == .pomodoro, let ai = merged.firstIndex(of: .agenda) {
                merged.insert(.pomodoro, at: ai + 1)
            } else {
                merged.append(t)
            }
        }
        return merged
    }()

    /// Tabs, die rechts neben der Notch sitzen (per Drag & Drop über die Notch ziehbar).
    @Published var rightTabs: Set<IslandTab> = {
        if let saved = UserDefaults.standard.stringArray(forKey: "rightTabs") {
            return Set(saved.compactMap(IslandTab.init(rawValue:)))
        }
        return defaultRightTabs
    }() {
        didSet {
            UserDefaults.standard.set(rightTabs.map(\.rawValue), forKey: "rightTabs")
        }
    }

    /// Ausgeblendete Tabs (Einstellungen › Tabs). „Start“ ist immer da.
    @Published var hiddenTabs: Set<IslandTab> = {
        var set = Set((UserDefaults.standard.stringArray(forKey: "hiddenTabs") ?? []).compactMap(IslandTab.init(rawValue:)))
        // Gemini-Tab nur von selbst zeigen, wenn Gemini, Antigravity oder die Gemini CLI installiert ist (einmalig festgelegt,
        // danach entscheidet die Einstellung unter „Tabs“)
        let d = UserDefaults.standard
        if !d.bool(forKey: "geminiTabDefaulted") {
            d.set(true, forKey: "geminiTabDefaulted")
            if !(GeminiService.antigravityIsInstalled || GeminiService.geminiAppIsInstalled || GeminiService.geminiCLIIsInstalled) {
                set.insert(.gemini)
                d.set(set.map(\.rawValue), forKey: "hiddenTabs")
            }
        }
        // Fokus-Tab ist optional: Standard ist die schlanke Fokus-Leiste direkt im Semester-Planer-Tab.
        if !d.bool(forKey: "pomodoroTabDefaulted") {
            d.set(true, forKey: "pomodoroTabDefaulted")
            set.insert(.pomodoro)
            d.set(set.map(\.rawValue), forKey: "hiddenTabs")
        }
        return set
    }() {
        didSet {
            UserDefaults.standard.set(hiddenTabs.map(\.rawValue), forKey: "hiddenTabs")
            if hiddenTabs.contains(tab) { tab = .home }
        }
    }

    func isVisible(_ t: IslandTab) -> Bool {
        if t == .pomodoro && !SemesterPlaner.isInstalled { return false }
        return t == .home || !hiddenTabs.contains(t)
    }
    func isRightTab(_ t: IslandTab) -> Bool { rightTabs.contains(t) }

    func setVisible(_ t: IslandTab, _ on: Bool) {
        guard t != .home else { return }
        if on { hiddenTabs.remove(t) } else { hiddenTabs.insert(t) }
    }

    func setRightTab(_ t: IslandTab, _ right: Bool) {
        if right { rightTabs.insert(t) } else { rightTabs.remove(t) }
    }

    var leftTabs: [IslandTab] { tabOrder.filter { isVisible($0) && !rightTabs.contains($0) } }
    var rightOrderedTabs: [IslandTab] { tabOrder.filter { isVisible($0) && rightTabs.contains($0) } }
    var orderedTabs: [IslandTab] { leftTabs + rightOrderedTabs }
    var orderedTabsAll: [IslandTab] {
        tabOrder.filter { !rightTabs.contains($0) } + tabOrder.filter { rightTabs.contains($0) }
    }

    /// Platziert einen Tab beim Ziehen links oder rechts der Notch an Position `index`.
    @discardableResult
    func placeTab(_ t: IslandTab, rightSide: Bool, index: Int) -> Bool {
        let otherLeft = leftTabs.filter { $0 != t }
        let otherRight = rightOrderedTabs.filter { $0 != t }
        let targetCount = rightSide ? otherRight.count : otherLeft.count
        let clamped = max(0, min(targetCount, index))
        if rightSide == rightTabs.contains(t) {
            let currentList = rightSide ? rightOrderedTabs : leftTabs
            if currentList.firstIndex(of: t) == clamped { return false }
        }
        var newLeft = otherLeft
        var newRight = otherRight
        if rightSide {
            newRight.insert(t, at: clamped)
            rightTabs.insert(t)
        } else {
            newLeft.insert(t, at: clamped)
            rightTabs.remove(t)
        }
        let hidden = tabOrder.filter { !isVisible($0) }
        let nextOrder = newLeft + newRight + hidden
        tabOrder = nextOrder
        UserDefaults.standard.set(nextOrder.map(\.rawValue), forKey: "tabOrder")
        return true
    }

    func moveTab(_ from: IslandTab, to: IslandTab) {
        var all = orderedTabsAll
        guard let i = all.firstIndex(of: from), let j = all.firstIndex(of: to) else { return }
        all.remove(at: i)
        all.insert(from, at: j)
        if rightTabs.contains(to) { rightTabs.insert(from) } else { rightTabs.remove(from) }
        tabOrder = all
        UserDefaults.standard.set(all.map(\.rawValue), forKey: "tabOrder")
    }

    /// Tab um eine Position nach oben (-1) oder unten (+1) schieben
    func moveTab(_ t: IslandTab, by delta: Int) {
        var o = orderedTabsAll
        guard let i = o.firstIndex(of: t) else { return }
        let j = i + delta
        guard j >= 0, j < o.count else { return }
        o.swapAt(i, j)
        tabOrder = o
        UserDefaults.standard.set(o.map(\.rawValue), forKey: "tabOrder")
    }

    /// Für Listen mit Drag & Drop (onMove)
    func moveTabs(fromOffsets: IndexSet, toOffset: Int) {
        var o = orderedTabsAll
        o.move(fromOffsets: fromOffsets, toOffset: toOffset)
        tabOrder = o
        UserDefaults.standard.set(o.map(\.rawValue), forKey: "tabOrder")
    }

    func resetTabOrder() {
        tabOrder = IslandTab.allCases
        rightTabs = Self.defaultRightTabs
        UserDefaults.standard.removeObject(forKey: "tabOrder")
        UserDefaults.standard.removeObject(forKey: "rightTabs")
    }
    var holdDrop = false

    private var bag = Set<AnyCancellable>()
    private var recomputePending = false
    private var toastWork: DispatchWorkItem?
    private var hudWork: DispatchWorkItem?
    private var hoverWork: DispatchWorkItem?

    // MARK: Geometrie

    /// Breite des linken Flügels (Symbol, ggf. Anzahl) – links neben der Notch
    private func leadingWidth(_ k: ActivityKind) -> CGFloat {
        var w: CGFloat
        switch k {
        case .media: w = 36
        case .call: w = 54
        case .claude: w = 34 + CompactCount.width(ClaudeTabView.activeStatuses.busyCount)
        case .gemini: w = 34 + CompactCount.width(GeminiTabView.activeStatuses.busyCount)
        case .ringing, .permission: return 0
        default: w = 32
        }
        if secondary != nil { w += Self.secondaryWidth }
        return w
    }
    static let secondaryWidth: CGFloat = 25

    /// Breite des rechten Flügels (Zeit, Fortschritt, Punkte) – rechts neben der Notch
    private func trailingWidth(_ k: ActivityKind) -> CGFloat {
        switch k {
        case .media: return 36
        case .timer, .pomodoro, .claude, .gemini: return 54
        case .sessions: return StatusDots.width(ClaudeTabView.activeStatuses.count)
        case .geminiSessions: return StatusDots.width(GeminiTabView.activeStatuses.count)
        case .call: return CallMonitor.shared.micMuted ? 74 : 54
        case .meeting: return 76
        case .download: return DownloadMonitor.shared.active.first?.progress == nil ? 68 : 34
        case .mic: return 34
        case .camera: return 26
        case .ringing, .permission: return 0
        }
    }

    /// Form der kleinen Insel. Sie verdeckt nie ein Menüleisten-Symbol: Reicht der Platz rechts nicht,
    /// wandert der rechte Inhalt neben das Symbol links bzw. entfällt, wenn auch dort Menüs stehen.
    struct CompactShape: Equatable {
        enum Mode: Equatable { case normal, stackedLeft, iconOnly }
        var left: CGFloat = 0
        var right: CGFloat = 0
        var mode = Mode.normal
        var showsSecondary = true
        /// Verschiebung der Mitte gegenüber der Notch
        var shift: CGFloat { (right - left) / 2 }
    }

    var compactShape: CompactShape {
        guard case .compact(let k) = presentation, k != .ringing, k != .permission else { return CompactShape() }
        let l = leadingWidth(k), r = trailingWidth(k)
        let normal = CompactShape(left: l, right: r)
        // Grenzen gelten für den Hauptbildschirm (dort werden sie gemessen)
        guard hasNotch, let primary = NSScreen.screens.first, abs(primary.frame.width - screenWidth) < 1 else { return normal }
        return Self.fitCompact(left: l, right: r, secondary: secondary != nil,
                               freeLeft: menuBarLeftLimit.map { primary.frame.midX - notchSize.width / 2 - $0 },
                               freeRight: menuBarRightLimit.map { $0 - primary.frame.midX - notchSize.width / 2 })
    }

    /// Reine Rechnung (getestet): passt die Form in den freien Platz links und rechts der Notch?
    static func fitCompact(left l: CGFloat, right r: CGFloat, secondary: Bool,
                           freeLeft: CGFloat?, freeRight: CGFloat?) -> CompactShape {
        let ear: CGFloat = 8   // geschwungenes „Ohr“ plus etwas Luft
        let fitsRight = freeRight.map { r + ear <= $0 } ?? true
        func fitsLeft(_ w: CGFloat) -> Bool { freeLeft.map { w + ear <= $0 } ?? true }
        let slim = secondary ? l - secondaryWidth : l
        if fitsRight {
            if fitsLeft(l) || !secondary { return CompactShape(left: l, right: r) }
            return CompactShape(left: slim, right: r, showsSecondary: false)
        }
        if fitsLeft(slim + r) { return CompactShape(left: slim + r, right: 0, mode: .stackedLeft, showsSecondary: false) }
        return CompactShape(left: slim, right: 0, mode: .iconOnly, showsSecondary: false)
    }

    /// So weit liegt die Mitte der Insel neben der Mitte der Notch (nur in der kompakten Form)
    var islandShift: CGFloat { compactShape.shift }

    func bodySize(_ p: Presentation) -> CGSize {
        if case .compact(let k) = p, k != .ringing, k != .permission {
            let c = compactShape
            return CGSize(width: notchSize.width + c.left + c.right, height: notchSize.height)
        }
        return naturalBodySize(p)
    }

    private func naturalBodySize(_ p: Presentation) -> CGSize {
        let n = notchSize
        switch p {
        case .idle: return n
        case .compact(let k):
            if k == .ringing { return toastSize(large: true) }
            if k == .permission {
                let p = ClaudeService.shared.permission
                var head: CGFloat = p?.detail.isEmpty == false ? 72 : 56
                if p?.allowsText == true { head += 40 }
                if (p?.title.count ?? 0) > 70 { head += 17 }
                if p?.kind == .question {
                    let opts = p?.options ?? []
                    var rows = opts.filter { $0.role == .other }.reduce(CGFloat(0)) { $0 + ($1.detail.isEmpty && $1.label.count < 60 ? 31 : 41) }
                    if opts.contains(where: { $0.role != .other }) { rows += 34 }
                    return CGSize(width: max(notchSize.width + 360, 540), height: notchSize.height + head + rows + 14)
                }
                let wide = (p?.options.count ?? 0) > 3
                return CGSize(width: max(notchSize.width + (wide ? 420 : 330), wide ? 620 : 520), height: notchSize.height + head + 36)
            }
            return n   // kompakte Formen rechnet compactShape
        case .toast(let t):
            if let m = t.message {
                var h: CGFloat = 64
                if m.text.count > 52 { h += 16 }
                if m.count > 1 { h += m.count > 2 ? 34 : 28 }
                return CGSize(width: max(notchSize.width + 300, 480), height: notchSize.height + h)
            }
            return toastSize(large: t.large)
        case .hud: return CGSize(width: n.width + 2 * 76, height: n.height)
        case .expanded:
            let s = expandedSize()
            return CGSize(width: min(s.width, screenWidth - 2 * 14 - 24), height: s.height)
        }
    }

    /// Eine Breite für alle Tabs – die Insel springt beim Wechseln nicht hin und her. Nur die Höhe passt sich dem Inhalt an.
    var expandedWidth: CGFloat {
        let n = notchSize.width
        let left = TabStrip.width(of: leftTabs) + TabStrip.edge + 8
        let right = TabStrip.width(of: rightOrderedTabs) + TabStrip.controls + TabStrip.edge + 8
        return max(660, n + 2 * max(left, right))
    }

    func expandedSize() -> CGSize {
        let w = expandedWidth
        let chrome = notchSize.height + Theme.contentTop + Theme.contentBottom   // Kopfzeile + Ränder
        if dropMode { return CGSize(width: w, height: chrome + (Converter.options(for: dragURLs).isEmpty ? 130 : 202)) }
        let content: CGFloat
        switch tab {
        case .home: content = HomeView.height
        case .shelf: content = ShelfStore.shared.items.isEmpty ? 104 : 142
        case .timer: content = TimerTabView.height
        case .pomodoro: content = 152
        case .claude: content = ClaudeTabView.height
        case .gemini: content = GeminiTabView.height
        case .web: content = WebFavorites.shared.rows > 1 ? 144 : 70
        case .colors: content = 162
        case .audio: content = AudioTabView.height
        case .mirror: content = 154
        case .widgets: content = widgetTab == .system ? 128 : 152
        case .agenda: content = AgendaTabView.height
        }
        return CGSize(width: w, height: min(chrome + content, 376))
    }

    private func toastSize(large: Bool) -> CGSize {
        CGSize(width: max(notchSize.width + 210, 400), height: notchSize.height + (large ? 62 : 48))
    }

    func radii(_ p: Presentation) -> (top: CGFloat, bottom: CGFloat) {
        switch p {
        case .idle: return (6, 11)
        case .compact(let k): return (k == .ringing || k == .permission) ? (10, 26) : (6, 14)
        case .hud: return (6, 14)
        case .toast: return (10, 26)
        case .expanded: return (14, 32)
        }
    }

    func spring(for p: Presentation) -> Animation {
        switch p {
        case .expanded: return .spring(response: 0.44, dampingFraction: 0.74)
        case .idle: return .spring(response: 0.4, dampingFraction: 0.84)
        default: return .spring(response: 0.42, dampingFraction: 0.68)
        }
    }

    /// Rechteck der Insel (inkl. "Ohren") relativ zur Bildschirmoberkante, Breite zentriert.
    func outerSize(_ p: Presentation) -> CGSize {
        let s = bodySize(p), r = radii(p)
        return CGSize(width: s.width + 2 * r.top, height: s.height)
    }

    /// Erstes sichtbares Menüleisten-Element rechts der Notch bzw. Ende der App-Menüs links (globale x, nur Hauptbildschirm).
    @Published var menuBarRightLimit: CGFloat?
    @Published var menuBarLeftLimit: CGFloat?

    /// Hat der Nutzer die ausgeblendeten Symbole aufgeklappt? Sie stehen dann direkt neben der Notch – die kleine Insel macht Platz.
    @Published var menuBarOverflowOpen = false {
        didSet { if oldValue != menuBarOverflowOpen { update() } }
    }

    var secondary: ActivityKind? {
        guard case .compact(let k) = presentation, k != .ringing, k != .permission else { return nil }
        return activities.first {
            $0 != k && $0 != .ringing && $0 != .permission
                && !((k == .sessions && $0 == .claude) || (k == .claude && $0 == .sessions))
                && !((k == .geminiSessions && $0 == .gemini) || (k == .gemini && $0 == .geminiSessions))
        }
    }

    // MARK: Verknüpfung mit den Diensten

    func bind() {
        let pubs: [AnyPublisher<Void, Never>] = [
            MediaController.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            CallMonitor.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            TimerService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            ClaudeService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            SessionStore.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            GeminiService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            GeminiSessionStore.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            GeminiUsage.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            SemesterPlanerPomodoro.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            CalendarService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            DownloadMonitor.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            WebFavorites.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            CameraMonitor.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            ShelfStore.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            AudioDevices.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            RemindersService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(pubs)
            .sink { [weak self] in self?.setNeedsRecompute() }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in self?.setNeedsRecompute() }
            .store(in: &bag)
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.recompute() }
        // Wächter: Offen bleibt die Insel nur, solange der Zeiger darauf ist, ein Sekunden-Timer läuft
        // (z. B. nach Konvertieren/Pipette) oder die Stecknadel gesetzt ist.
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.watchdog() }
        recompute()
    }

    func setNeedsRecompute() {
        guard !recomputePending else { return }
        recomputePending = true
        DispatchQueue.main.async { [weak self] in
            self?.recomputePending = false
            self?.recompute()
        }
    }

    /// Ordnet Claude- und Gemini-Aktivitäten nach echter Dringlichkeit (Blockiert > Aktiv arbeitend > Fertig)
    /// statt pauschal immer Claude vor Gemini zu setzen. Bei gleicher Dringlichkeit gewinnt die aktive App im Vordergrund.
    static func prioritizeAIActivities(
        claudeStandaloneActive: Bool,
        claudeStandaloneWaiting: Bool,
        claudeCodeStatus: SessionStatus?,
        geminiDesktopActive: Bool,
        geminiDesktopWaiting: Bool,
        geminiSessionStatus: SessionStatus?,
        frontmostBundleID: String?
    ) -> [ActivityKind] {
        let geminiFront = frontmostBundleID == Const.antigravityBundle || frontmostBundleID == Const.geminiBundle

        func tier(standalone: Bool, standaloneWaiting: Bool, session: SessionStatus?) -> Int? {
            if (standalone && standaloneWaiting) || session == .blocked { return 0 }
            if standalone || session == .working { return 1 }
            if session == .done { return 2 }
            return nil
        }

        let claudeTier = tier(standalone: claudeStandaloneActive, standaloneWaiting: claudeStandaloneWaiting, session: claudeCodeStatus)
        let geminiTier = tier(standalone: geminiDesktopActive, standaloneWaiting: geminiDesktopWaiting, session: geminiSessionStatus)

        var claudeKinds: [ActivityKind] = []
        if claudeCodeStatus == .blocked {
            claudeKinds.append(.sessions)
            if claudeStandaloneActive { claudeKinds.append(.claude) }
        } else if claudeStandaloneActive {
            claudeKinds.append(.claude)
            if claudeCodeStatus != nil { claudeKinds.append(.sessions) }
        } else if claudeCodeStatus != nil {
            claudeKinds.append(.sessions)
        }

        var geminiKinds: [ActivityKind] = []
        if geminiSessionStatus == .blocked {
            geminiKinds.append(.geminiSessions)
            if geminiDesktopActive { geminiKinds.append(.gemini) }
        } else if geminiDesktopActive && geminiSessionStatus == .working {
            if frontmostBundleID == Const.geminiBundle {
                geminiKinds.append(contentsOf: [.gemini, .geminiSessions])
            } else {
                geminiKinds.append(contentsOf: [.geminiSessions, .gemini])
            }
        } else if geminiDesktopActive {
            geminiKinds.append(.gemini)
            if geminiSessionStatus != nil { geminiKinds.append(.geminiSessions) }
        } else if geminiSessionStatus != nil {
            geminiKinds.append(.geminiSessions)
        }

        switch (claudeTier, geminiTier) {
        case (nil, nil): return []
        case (_?, nil): return claudeKinds
        case (nil, _?): return geminiKinds
        case let (ct?, gt?):
            if gt < ct || (gt == ct && geminiFront) {
                return geminiKinds + claudeKinds
            }
            return claudeKinds + geminiKinds
        }
    }

    private static func highestStatus(_ statuses: [SessionStatus]) -> SessionStatus? {
        if statuses.contains(.blocked) { return .blocked }
        if statuses.contains(.working) { return .working }
        if statuses.contains(.done) { return .done }
        return nil
    }

    func recompute() {
        var a: [ActivityKind] = []
        if ClaudeService.shared.permission != nil { a.append(.permission) }
        let calls = CallMonitor.shared
        if Prefs.on(Prefs.detectCalls) {
            if calls.ringing != nil { a.append(.ringing) }
            if calls.active != nil { a.append(.call) }
        }
        let claudeStatuses = Prefs.on(Prefs.showSessions)
            ? SessionStore.shared.sessions.map { SessionStore.shared.displayStatus($0) }
            : []
        let claudeCodeStatus = Self.highestStatus(claudeStatuses)
        let claudeStandalone = ClaudeService.shared.isPrimary && ClaudeService.hasStandaloneTask(
            current: ClaudeService.shared.current,
            codeSessions: SessionStore.shared.sessions,
            displayStatus: { SessionStore.shared.displayStatus($0) },
            desktopSessions: ClaudeService.shared.desktopSessions
        )

        let geminiStatuses = Prefs.on(Prefs.showGeminiSessions)
            ? GeminiSessionStore.shared.sessions.map { GeminiSessionStore.shared.displayStatus($0) }
            : []
        let geminiSessionStatus = Self.highestStatus(geminiStatuses)
        let geminiStandalone = GeminiService.shared.current != nil && GeminiService.shared.isPrimary

        let aiActivities = Self.prioritizeAIActivities(
            claudeStandaloneActive: claudeStandalone,
            claudeStandaloneWaiting: ClaudeService.shared.current?.state == .waiting,
            claudeCodeStatus: claudeCodeStatus,
            geminiDesktopActive: geminiStandalone,
            geminiDesktopWaiting: GeminiService.shared.current?.state == .waiting,
            geminiSessionStatus: geminiSessionStatus,
            frontmostBundleID: AppInfo.frontmost
        )
        a.append(contentsOf: aiActivities)

        if TimerService.shared.hasActive { a.append(.timer) }
        if Prefs.on(Prefs.showPomodoro), SemesterPlanerPomodoro.shared.isActive { a.append(.pomodoro) }
        if ClaudeService.shared.current != nil && !a.contains(.claude) { a.append(.claude) }
        if GeminiService.shared.current != nil && !a.contains(.gemini) { a.append(.gemini) }
        if Prefs.on(Prefs.showMedia), MediaController.shared.now?.isPlaying == true { a.append(.media) }
        if Prefs.on(Prefs.showCalendar), CalendarService.shared.soon != nil { a.append(.meeting) }
        if Prefs.on(Prefs.showDownloads), !DownloadMonitor.shared.active.isEmpty { a.append(.download) }
        if Prefs.on(Prefs.showPrivacy), calls.active == nil {
            if CameraMonitor.shared.inUse && !MirrorState.active { a.append(.camera) }
            else if !calls.micApps.isEmpty { a.append(.mic) }
        }
        if a != activities {
            let newRinging = (a.first == .ringing && activities.first != .ringing)
            activities = a
            if newRinging { haptic() }
            update()
        }
        // Ändert sich nur die Größe (neue Sitzung, Datei in der Ablage …), die Insel trotzdem neu zeichnen
        let size = bodySize(presentation)
        if size != lastSize || compactShape != lastShape {
            lastSize = size
            lastShape = compactShape
            objectWillChange.send()
        }
    }
    private var lastSize = CGSize.zero
    private var lastShape = CompactShape()

    private func update() {
        let p: Presentation
        if activities.first == .permission && !dropMode { p = .compact(.permission) }
        else if let t = toast, !t.buttons.isEmpty, !dropMode { p = .toast(t) }   // z. B. Timer-Alarm mit „Stopp“ – auch über offenem Tab
        else if isExpanded || dropMode { p = .expanded }
        else if activities.first == .ringing { p = .compact(.ringing) }
        else if let t = toast { p = .toast(t) }
        else if let h = hud { p = .hud(h) }
        else if let a = activities.first, !menuBarOverflowOpen || a == .permission { p = .compact(a) }
        else { p = .idle }
        if p != presentation { presentation = p }
    }

    // MARK: Toasts & HUD

    private var toastClickMonitor: Any?

    func show(_ t: Toast) {
        toastWork?.cancel()
        if toast?.id != t.id { toast?.onDismiss?() }
        DevBridge.log(t.message == nil ? "Hinweis: \(t.title) · \(t.subtitle ?? "")" : "Hinweis: Nachricht")
        toast = t
        update()
        haptic()
        scheduleToastEnd(t, after: t.duration)
        if let m = toastClickMonitor { NSEvent.removeMonitor(m); toastClickMonitor = nil }
        if t.file != nil {
            // Klick irgendwo anders → Dokument ausblenden
            toastClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.toast?.id == t.id, !self.hovering else { return }
                    self.dismissToast(id: t.id)
                }
            }
        }
    }

    private func scheduleToastEnd(_ t: Toast, after: TimeInterval) {
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.toast?.id == t.id else { return }
            // Dokument-Hinweis bleibt, solange die Maus darauf zeigt oder gerade gezogen wird
            if t.staysOnHover && (self.hovering || NSEvent.pressedMouseButtons & 1 == 1) {
                self.scheduleToastEnd(t, after: 0.8)
                return
            }
            // Kam die Nachricht, während die Insel offen war, hat man sie nicht gesehen → nach dem Schließen noch zeigen
            if t.message != nil, self.isExpanded, Date().timeIntervalSince(t.createdAt) < 60 {
                self.scheduleToastEnd(t, after: 3)
                return
            }
            self.dismissToast(id: t.id)
        }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: w)
    }

    func dismissToast(id: UUID? = nil) {
        guard let t = toast else { return }
        if let id, t.id != id { return }
        if let m = toastClickMonitor { NSEvent.removeMonitor(m); toastClickMonitor = nil }
        toast = nil
        t.onDismiss?()
        update()
    }

    func showHUD(_ h: HUDKind) {
        guard !isExpanded, toast == nil else { return }
        hud = h
        update()
        hudWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            self?.hud = nil
            self?.update()
        }
        hudWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
    }

    // MARK: Öffnen / Schließen

    func setHover(_ inside: Bool) {
        if ColorStore.shared.picking { return }   // während der Pipette nicht aufklappen
        guard inside != hovering else { return }
        hovering = inside
        hoverWork?.cancel()
        if inside {
            guard Prefs.on(Prefs.hoverToOpen), !isExpanded else { return }
            if case .compact(.ringing) = presentation { return }
            if case .compact(.permission) = presentation { return }
            // Dokument zum Ziehen oder Hinweis mit Knöpfen (z. B. „Timer abgelaufen · Stopp“): nicht aufklappen,
            // sonst verschwinden die Knöpfe unter dem Mauszeiger.
            // Nachrichten bleiben unter dem Zeiger stehen, damit man sie in Ruhe lesen und anklicken kann.
            if case .toast(let t) = presentation, t.staysOnHover { return }
            let w = DispatchWorkItem { [weak self] in self?.expand(tab: self?.hoverTab()) }
            hoverWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, Opt.double(Opt.hoverDelay)), execute: w)
        } else if isExpanded && !isHeld && !dropMode {
            let w = DispatchWorkItem { [weak self] in self?.collapse() }
            hoverWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
        }
    }

    /// Feste Tabs nur, wenn der Zeiger direkt auf den Ampeln (→ Claude) oder auf der Musik (→ Start mit Player)
    /// steht. Sonst nil → normales Verhalten (zuletzt geöffneter Tab bzw. Standard).
    func hoverTab() -> IslandTab? {
        guard case .compact(let k) = presentation, let screen = hostView?.window?.screen else { return nil }
        let dx = NSEvent.mouseLocation.x - screen.frame.midX
        let notchHalf = notchSize.width / 2
        let c = compactShape
        let t: IslandTab?
        if let sec = secondary, c.showsSecondary, dx < -notchHalf, dx > -notchHalf - Self.secondaryWidth - 4 {
            t = sec == .media ? .home : sec.tab             // zweites Symbol direkt neben der Notch
        } else if k == .sessions || k == .claude {
            // Bei aktiver Claude-Pille öffnet Hover auf die ganze Pille direkt Claude (bei „Aus“ nur die Flügel)
            t = (ClaudeService.shared.primaryMode != .off || abs(dx) > notchHalf) ? .claude : nil
        } else if k == .geminiSessions || k == .gemini {
            t = (GeminiService.shared.primaryMode != .off || abs(dx) > notchHalf) ? .gemini : nil
        } else if k == .pomodoro || k == .timer {
            t = k.tab
        } else if k == .media {
            t = abs(dx) > notchHalf ? .home : nil           // Cover links, Equalizer rechts
        } else {
            t = nil
        }
        return t
    }

    func expand(tab t: IslandTab? = nil) {
        if let t { tab = t } else if !isExpanded { tab = defaultTab() }
        if !isVisible(tab) { tab = .home }
        guard !isExpanded else { return }
        isExpanded = true
        update()
        haptic()
    }

    func collapse() {
        guard isExpanded else { return }
        if !dropMode { lastTab = tab }
        isExpanded = false
        pinned = false
        holds = []
        hostView?.window?.resignKey()
        update()
    }

    func toggle() { isExpanded ? collapse() : expand() }

    private var awaySince: Date?
    private func watchdog() {
        guard isExpanded, !hovering, !isHeld, !dropMode, NSEvent.pressedMouseButtons & 1 == 0 else {
            awaySince = nil
            return
        }
        if awaySince == nil { awaySince = Date() }
        if let a = awaySince, Date().timeIntervalSince(a) > 0.6 {
            awaySince = nil
            collapse()
        }
    }

    // MARK: Offen halten (z. B. nach Konvertieren oder Pipette)

    private var holdMonitor: Any?
    private var holdTimer: Timer?

    /// Insel mindestens `seconds` offen lassen; ein Klick außerhalb schließt sie früher.
    /// Zeigt die Maus auf die Insel oder wird gerade gezogen, bleibt sie offen, bis man fertig ist.
    func holdOpen(seconds: TimeInterval) {
        releaseHold(collapse: false)
        holds.insert("timed")
        holdMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            DispatchQueue.main.async { self?.releaseHold(collapse: true) }
        }
        holdTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.releaseHold(collapse: true)
        }
    }

    func releaseHold(collapse: Bool) {
        if let m = holdMonitor { NSEvent.removeMonitor(m) }
        holdMonitor = nil
        holdTimer?.invalidate()
        holdTimer = nil
        guard collapse else { return }
        // Während gerade etwas herausgezogen wird, nicht zuklappen – kurz später erneut prüfen
        if NSEvent.pressedMouseButtons & 1 == 1 {
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                self?.releaseHold(collapse: true)
            }
            return
        }
        holds.remove("timed")
        if !hovering && !isHeld { self.collapse() }
    }

    /// Zuletzt benutzter Tab – wird beim normalen Öffnen wieder geöffnet (Claude ausgenommen).
    private var lastTab: IslandTab?

    /// Normales Öffnen: Claude, wenn es gerade Haupt-Tab ist; sonst der zuletzt geöffnete Tab
    /// (war das Claude, geht es auf Start).
    func defaultTab() -> IslandTab {
        // „Claude / Gemini als Haupt-Tab“: blockierte zuerst, dann aktiv arbeitende, erst danach fertige Pille
        let claude = ClaudeService.shared
        let gemini = GeminiService.shared
        let front = AppInfo.frontmost
        let geminiFront = front == Const.antigravityBundle || front == Const.geminiBundle

        let claudeEligible = isVisible(.claude) && claude.primaryMode != .off
        let geminiEligible = isVisible(.gemini) && gemini.primaryMode != .off

        let claudeBlocked = claudeEligible && (
            claude.current?.state == .waiting
                || SessionStore.shared.sessions.contains { SessionStore.shared.displayStatus($0) == .blocked }
        )
        let geminiBlocked = geminiEligible && (
            gemini.current?.state == .waiting
                || GeminiSessionStore.shared.sessions.contains { GeminiSessionStore.shared.displayStatus($0) == .blocked }
        )
        if claudeBlocked && geminiBlocked { return geminiFront ? .gemini : .claude }
        if claudeBlocked { return .claude }
        if geminiBlocked { return .gemini }

        let claudeWorking = claudeEligible && (
            claude.isPrimary || claude.current != nil
                || SessionStore.shared.sessions.contains { SessionStore.shared.displayStatus($0) == .working }
        )
        let geminiWorking = geminiEligible && (
            gemini.isPrimary || gemini.current != nil
                || GeminiSessionStore.shared.sessions.contains { GeminiSessionStore.shared.displayStatus($0) == .working }
        )
        if claudeWorking && geminiWorking {
            if case .compact(let k) = presentation {
                if k == .gemini || k == .geminiSessions { return .gemini }
                if k == .claude || k == .sessions { return .claude }
            }
            return geminiFront ? .gemini : .claude
        }
        if claudeWorking { return .claude }
        if geminiWorking { return .gemini }

        // Niemand arbeitet gerade, aber die kompakte Notch zeigt noch eine frisch fertige Session
        if case .compact(let k) = presentation {
            if (k == .claude || k == .sessions), claudeEligible { return .claude }
            if (k == .gemini || k == .geminiSessions), geminiEligible { return .gemini }
            if k == .pomodoro { return k.tab }
        }
        if activities.first == .pomodoro { return ActivityKind.pomodoro.tab }
        if let t = lastTab { return (t == .claude || t == .gemini) ? .home : t }
        if let t = IslandTab(rawValue: UserDefaults.standard.string(forKey: Prefs.defaultTab) ?? "auto"),
           t != .claude && t != .gemini { return t }
        return activities.first == .timer ? .timer : .home
    }

    // MARK: Tabs per Trackpad-Wischen wechseln (zwei Finger links/rechts, solange die Insel offen ist)

    private var swipeMonitor: Any?
    private var swipeAccum: CGFloat = 0
    private var swipeFired = false
    private var swipePassThrough = false

    func installSwipeMonitor() {
        guard swipeMonitor == nil else { return }
        swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            self?.handleSwipe(e) ?? e
        }
    }

    private func handleSwipe(_ e: NSEvent) -> NSEvent? {
        guard isExpanded, !dropMode, draggingTab == nil, e.hasPreciseScrollingDeltas,
              let host = hostView, e.window === host.window else { return e }
        // Nachlauf (Schwung) einer Geste, die schon einen Tab gewechselt hat, schlucken
        if e.momentumPhase != [] { return swipeFired ? nil : e }
        if e.phase == .began || e.phase == .mayBegin {
            swipeAccum = 0
            swipeFired = false
            // Liegt unter dem Zeiger etwas, das selbst seitlich scrollt (z. B. Ablage), bleibt Wischen dort normales Scrollen
            swipePassThrough = Self.scrollsHorizontally(host.hitTest(host.convert(e.locationInWindow, from: nil)))
        }
        if swipePassThrough { return e }
        let dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        guard abs(dx) > abs(dy) * 1.2 || swipeFired else { return e }
        // Fingerbewegung (unabhängig von „Natürliches Scrollen“): negativ = nach links
        swipeAccum += e.isDirectionInvertedFromDevice ? dx : -dx
        if !swipeFired, abs(swipeAccum) > 45 {
            swipeFired = true
            stepTab(swipeAccum < 0 ? 1 : -1)
        }
        if e.phase == .ended || e.phase == .cancelled { swipeAccum = 0 }
        return nil
    }

    private static func scrollsHorizontally(_ v: NSView?) -> Bool {
        var v = v
        while let cur = v {
            if let sv = cur as? NSScrollView, let doc = sv.documentView, doc.frame.width > sv.contentSize.width + 1 { return true }
            v = cur.superview
        }
        return false
    }

    /// Zum nächsten (+1) bzw. vorherigen (−1) sichtbaren Tab, in der Reihenfolge der Tab-Leiste
    func stepTab(_ d: Int) {
        let tabs = orderedTabs
        guard !tabs.isEmpty else { return }
        let i = tabs.firstIndex(of: tab) ?? 0
        let j = i + d
        guard j >= 0, j < tabs.count else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = tabs[j] }
        DevBridge.log("Wischen → Tab \(tabs[j].rawValue)")
        haptic()
    }

    func beginDrop() {
        guard !dropMode else { return }
        dropMode = true
        update()
        haptic()
    }

    func endDrop() {
        guard dropMode else { return }
        dropMode = false
        if hovering { isExpanded = true } else { isExpanded = false }
        update()
    }
}

enum MirrorState { static var active = false }
