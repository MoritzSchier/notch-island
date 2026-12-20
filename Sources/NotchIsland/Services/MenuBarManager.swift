import AppKit
import ApplicationServices
import Combine

/// Ein Symbol rechts in der Menüleiste (Status-Item einer App), wie es der macOS-MenuBarAgent anzeigt.
struct BarEntry: Identifiable {
    let pid: pid_t
    let bundleID: String
    let name: String
    let frame: CGRect?          // nil = gerade ausgeblendet (im macOS-Überlauf)
    let element: AXUIElement?   // drückbares Element, wenn sichtbar
    var id: String { bundleID.isEmpty ? "pid\(pid)" : bundleID }
    var hidden: Bool { frame == nil }
}

/// Aufräumen der rechten Menüleiste unter macOS 27 (MenuBarAgent).
///
/// macOS blendet von sich aus nur so viele Symbole aus, wie neben der Notch keinen Platz haben – immer die ganz
/// linken – und klappt sie direkt neben der Notch auf (dort liegt die Insel darüber). Notch Island ordnet die
/// Symbole deshalb nach Wichtigkeit: wichtige rechts, selten genutzte links. Ein unsichtbarer Platzhalter
/// zwischen beiden Gruppen nimmt genau so viel Platz ein, dass macOS alle selten genutzten in den Überlauf
/// schiebt. Erreichbar sind sie dann über das Notch-Island-Menü ganz rechts.
final class MenuBarManager: ObservableObject {
    static let shared = MenuBarManager()

    enum Placement: String { case auto, top, menu }

    struct Snapshot {
        var entries: [BarEntry] = []          // Drittanbieter-Apps, links → rechts (ausgeblendete zuerst)
        var indicator: AXUIElement?
        var indicatorFrame: CGRect?
        var expanded = false
        var main: (AXUIElement, CGRect)?      // eigenes Menü-Symbol
        var spacer: (AXUIElement, CGRect)?    // eigener Platzhalter (nil = ausgeblendet)
        var firstVisibleX: CGFloat?           // erstes sichtbares Element rechts der Notch (Pill, Pfeil, Symbol)
    }

    @Published private(set) var entries: [BarEntry] = []
    @Published private(set) var busy = false
    @Published private(set) var lastMessage: String?

    static let enabledKey = "menuBarTidy"
    static let overridesKey = "menuBarOverrides"
    static let clicksKey = "menuBarClicks"
    static let sinceKey = "menuBarTrackSince"
    static let spacerKey = "menuBarSpacerLength"
    static let mainLabel = "Notch Island"
    static let spacerLabel = "Notch Island – Platzhalter"

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// Platzhalter als Live-Aktivität ganz links neben der Notch (macOS 27.3+). Dann bleibt rechts alles
    /// rechtsbündig – auch der macOS-Pfeil –, und die Insel liegt nur über Pills, sie muss nicht ausweichen.
    var pillMode: Bool { SpacerPill.supported && SpacerPill.enabled && !UserDefaults.standard.bool(forKey: "menuBarNoPill") }
    /// Für die Insel (wird oft abgefragt): zuletzt bekannter Stand
    private(set) var pillActiveForIsland = false

    /// Pill-Modus: Pill nur, solange die Insel etwas zeigt (kompakt oder aufgeklappt) – im Ruhezustand übernimmt der
    /// unsichtbare Platzhalter in der Leiste. Beide nehmen gleich viel Platz ein, die seltenen Symbole bleiben versteckt.
    private(set) var usingPill = false
    private var stateTimer: Timer?
    private var wantSince = Date()
    private var lastWant = false

    private var storedLength: CGFloat { max(1, CGFloat(UserDefaults.standard.double(forKey: Self.spacerKey))) }

    private var spacerLength: CGFloat {
        usingPill ? CGFloat(SpacerPill.currentWidth ?? 1) : (spacerItem?.length ?? 1)
    }

    private func setSpacerLength(_ l: CGFloat) {
        let w = max(1, min(900, l.rounded()))
        UserDefaults.standard.set(Double(w), forKey: Self.spacerKey)
        if usingPill { SpacerPill.set(width: Double(w)) } else { setSpacer(w, store: false) }
    }

    private var islandShowsSomething: Bool {
        switch IslandModel.shared.presentation {
        case .compact, .expanded: return true
        default: return false
        }
    }

    private func checkState() {
        guard enabled, pillMode, !busy else { return }
        let want = forcedState ?? islandShowsSomething
        if want != lastWant { lastWant = want; wantSince = Date() }
        // Pill schnell zeigen, aber erst nach kurzer Ruhe wieder gegen den Platzhalter tauschen (kein Flackern)
        let delay: TimeInterval = want ? 0.3 : 2.5
        guard want != usingPill, Date().timeIntervalSince(wantSince) >= delay else { return }
        switchTo(pill: want)
    }

    /// Nur für Tests (DevBridge „mbswitch“): Zustand erzwingen, nil = automatisch
    var forcedState: Bool?

    private func switchTo(pill: Bool) {
        let L = storedLength
        if spacerItem == nil { createSpacer() }
        if pill {
            usingPill = true
            SpacerPill.set(width: Double(L))
            // Erst wenn die Pill steht, den Platzhalter einklappen – sonst springen die Symbole zweimal
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { if self.usingPill { self.setSpacer(1, store: false) } }
        } else {
            usingPill = false
            setSpacer(L, store: false)
            SpacerPill.end()
        }
    }
    var available: Bool { agentPID != nil }

    private var spacerItem: NSStatusItem?
    private var lastSymbol = ""
    private weak var mainItem: NSStatusItem?
    private var clickMonitor: Any?
    private var fitTimer: Timer?
    private var fitting = false
    private var weExpanded = false
    private var bag = Set<AnyCancellable>()

    private static let systemOwners: Set<String> = ["com.apple.MenuBarAgent", "com.apple.systemuiserver", "com.apple.campo", "com.apple.controlcenter"]

    /// Bekannte Hintergrund-Helfer, auf die man selten klickt (Vorgabe „Ausklappen“, bis man sie oft benutzt).
    private static let rarelyUsed = [
        "com.malwarebytes", "com.displaylink", "com.microsoft.onedrive", "com.apple.textinputmenuagent",
        "com.google.geminimacos", "com.openai", "com.apphousekitchen.aldente", "com.knollsoft.rectangle",
        "com.mediaatelier.cheatsheet", "org.p0deje.maccy", "com.getdropbox", "com.google.drivefs", "com.adobe",
        "com.logi", "com.logitech", "com.docker", "com.nordvpn", "com.lwouis.alt-tab", "com.hegenberg",
        "com.surteesstudios", "com.jordanbaird", "com.bitdefender", "com.avast", "com.sophos", "com.crowdstrike",
        "com.synology", "com.western-digital", "com.teamviewer", "com.grammarly", "com.raycast",
    ]

    // MARK: Start

    func start(mainItem: NSStatusItem) {
        self.mainItem = mainItem
        if UserDefaults.standard.object(forKey: Self.sinceKey) == nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.sinceKey)
        }
        guard available else { return }
        installClickMonitor()
        applyEnabled()
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyEnabled() }
            .store(in: &bag)
    }

    private func applyEnabled() {
        let pa = enabled && pillMode
        if pa != pillActiveForIsland { pillActiveForIsland = pa; IslandModel.shared.objectWillChange.send() }
        let symbol = enabled && !pillMode ? "chevron.left.2" : "capsule.fill"
        if let b = mainItem?.button, lastSymbol != symbol {
            lastSymbol = symbol
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: Self.mainLabel)
            img?.isTemplate = true
            b.image = img
        }
        if enabled {
            if spacerItem == nil { createSpacer() }
            if pillMode {
                if stateTimer == nil {
                    let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in self?.checkState() }
                    RunLoop.main.add(t, forMode: .common)
                    stateTimer = t
                    switchTo(pill: islandShowsSomething)
                }
            } else if usingPill { usingPill = false; SpacerPill.end(); setSpacer(storedLength, store: false) }
            if fitTimer == nil {
                let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.fit() }
                RunLoop.main.add(t, forMode: .common)
                fitTimer = t
                refresh()
            }
        } else {
            fitTimer?.invalidate(); fitTimer = nil
            stateTimer?.invalidate(); stateTimer = nil
            if let s = spacerItem { NSStatusBar.system.removeStatusItem(s); spacerItem = nil }
            usingPill = false
            SpacerPill.end()
        }
    }

    private func createSpacer() {
        let s = NSStatusBar.system.statusItem(withLength: max(1, CGFloat(UserDefaults.standard.double(forKey: Self.spacerKey))))
        s.autosaveName = "NotchIslandSpacer"
        s.button?.title = ""
        s.button?.setAccessibilityLabel(Self.spacerLabel)
        s.button?.isEnabled = false
        spacerItem = s
    }

    private func setSpacer(_ length: CGFloat, store: Bool = true) {
        let l = max(1, min(1400, length.rounded()))
        if store { UserDefaults.standard.set(Double(l), forKey: Self.spacerKey) }
        guard let s = spacerItem, s.length != l else { return }
        s.length = l
    }

    // MARK: Auslesen

    static func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
        var v: AnyObject?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt); AXValueGetValue(s as! AXValue, .cgSize, &sz)
        let r = CGRect(origin: pt, size: sz)
        return r.width > 0 && r.minY < 40 ? r : nil
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }

    var agentPID: pid_t? { NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.MenuBarAgent" }?.processIdentifier }

    func snapshot() -> Snapshot {
        var snap = Snapshot()
        guard AXIsProcessTrusted(), let apid = agentPID else { return snap }
        let me = getpid()
        let app = AXUIElementCreateApplication(apid)
        var seen = Set<pid_t>()
        let mid = NSScreen.screens.first?.frame.midX ?? 0
        var minX = CGFloat.greatestFiniteMagnitude
        func note(_ f: CGRect?) { if let f, f.width < 300, f.minX > mid { minX = min(minX, f.minX) } }
        for win in Self.children(app) where (Self.attr(win, kAXRoleAttribute) as? String) == kAXWindowRole {
            for g in Self.children(win) {
                let ident = (Self.attr(g, "AXIdentifier") as? String) ?? ""
                note(Self.frame(g))
                if ident.hasPrefix("menu-bar-overflow-indicator") {
                    snap.indicator = g; snap.indicatorFrame = Self.frame(g); snap.expanded = ident.hasSuffix("-expanded")
                    continue
                }
                guard (Self.attr(g, kAXRoleAttribute) as? String) == kAXGroupRole,
                      let sub = Self.children(g).first(where: { (Self.attr($0, kAXRoleAttribute) as? String) == kAXApplicationRole }) else { continue }
                var pid: pid_t = 0; AXUIElementGetPid(sub, &pid)
                guard pid > 0, pid != me, !seen.contains(pid) else { continue }
                seen.insert(pid)
                let ra = NSRunningApplication(processIdentifier: pid)
                let bid = ra?.bundleIdentifier ?? ""
                guard !Self.systemOwners.contains(bid) else { continue }
                // Extras-Leiste der App = schmale AXMenuBar oben; fehlt sie, ist das Symbol ausgeblendet.
                let extras = Self.children(sub).first {
                    (Self.attr($0, kAXRoleAttribute) as? String) == kAXMenuBarRole && (Self.frame($0)?.width ?? 9999) < 300
                }
                let item = extras.flatMap { Self.children($0).first }
                let f = item.flatMap { Self.frame($0) }
                note(f)
                snap.entries.append(BarEntry(pid: pid, bundleID: bid, name: Self.displayName(ra, fallback: (Self.attr(sub, kAXTitleAttribute) as? String) ?? "?"),
                                             frame: f, element: f == nil ? nil : item))
            }
        }
        // Eigene Symbole direkt über die eigene Extras-Leiste
        let mine = AXUIElementCreateApplication(me)
        if let bar = Self.attr(mine, "AXExtrasMenuBar") {
            for k in Self.children(bar as! AXUIElement) {
                guard let f = Self.frame(k) else { continue }
                let d = (Self.attr(k, kAXDescriptionAttribute) as? String) ?? (Self.attr(k, kAXTitleAttribute) as? String) ?? ""
                if d == Self.spacerLabel { snap.spacer = (k, f) } else { snap.main = (k, f); note(f) }
            }
        }
        snap.entries.sort { ($0.frame?.minX ?? -1) < ($1.frame?.minX ?? -1) }
        snap.firstVisibleX = minX == .greatestFiniteMagnitude ? nil : minX
        return snap
    }

    func refresh() { entries = snapshot().entries }

    static func displayName(_ app: NSRunningApplication?, fallback: String) -> String {
        let bid = (app?.bundleIdentifier ?? "").lowercased()
        if bid == "com.apple.textinputmenuagent" { return tr("Eingabequelle") }
        if bid.hasPrefix("com.google.geminimacos") { return "Gemini" }
        if bid.hasPrefix("com.malwarebytes") { return "Malwarebytes" }
        if let outer = outerApp(app) { return FileManager.default.displayName(atPath: outer.path).replacingOccurrences(of: ".app", with: "") }
        var n = app?.localizedName ?? fallback
        for suf in ["UserAgent", "AppLauncher", "-Agent", " Agent", "Agent", "Helper"] where n.hasSuffix(suf) && n.count > suf.count + 2 {
            n = String(n.dropLast(suf.count)); break
        }
        return n
    }

    /// Hilfsprogramme liegen oft in einer anderen App (…/Foo.app/Contents/Library/LoginItems/Bar.app) – deren Name und Symbol nehmen.
    static func outerApp(_ app: NSRunningApplication?) -> URL? {
        guard let path = app?.bundleURL?.path else { return nil }
        let comps = path.components(separatedBy: "/")
        guard let i = comps.firstIndex(where: { $0.hasSuffix(".app") }), i < comps.count - 1 else { return nil }
        return URL(fileURLWithPath: comps[0...i].joined(separator: "/"))
    }

    static func icon(for e: BarEntry) -> NSImage {
        let ra = NSRunningApplication(processIdentifier: e.pid)
        let img = outerApp(ra).map { NSWorkspace.shared.icon(forFile: $0.path) } ?? ra?.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)!
        let copy = img.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    // MARK: Wichtigkeit

    var overrides: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.overridesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.overridesKey) }
    }

    func override(_ bundleID: String) -> Placement { Placement(rawValue: overrides[bundleID] ?? "") ?? .auto }

    func setOverride(_ bundleID: String, _ p: Placement) {
        var o = overrides
        o[bundleID] = p == .auto ? nil : p.rawValue
        overrides = o
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.fit() }
    }

    func clicks(_ bundleID: String) -> Int {
        let all = UserDefaults.standard.dictionary(forKey: Self.clicksKey) as? [String: [Double]] ?? [:]
        let cutoff = Date().timeIntervalSince1970 - 14 * 86400
        return (all[bundleID] ?? []).filter { $0 > cutoff }.count
    }

    private func recordClick(_ bundleID: String) {
        var all = UserDefaults.standard.dictionary(forKey: Self.clicksKey) as? [String: [Double]] ?? [:]
        let cutoff = Date().timeIntervalSince1970 - 14 * 86400
        all[bundleID] = Array(((all[bundleID] ?? []).filter { $0 > cutoff } + [Date().timeIntervalSince1970]).suffix(60))
        UserDefaults.standard.set(all, forKey: Self.clicksKey)
    }

    /// Wohin gehört ein Symbol? Eigene Wahl > oft benutzt (≥ 3 Klicks in 14 Tagen) > bekannter Hintergrund-Helfer > lange nicht benutzt.
    func placement(_ e: BarEntry) -> Placement {
        let o = override(e.bundleID)
        if o != .auto { return o }
        return autoPlacement(e)
    }

    func autoPlacement(_ e: BarEntry) -> Placement {
        let n = clicks(e.bundleID)
        if n >= 3 { return .top }
        let b = e.bundleID.lowercased()
        if Self.rarelyUsed.contains(where: { b.hasPrefix($0) }) { return .menu }
        let since = UserDefaults.standard.double(forKey: Self.sinceKey)
        if n == 0, since > 0, Date().timeIntervalSince1970 - since > 7 * 86400 { return .menu }
        return .top
    }

    func reason(_ e: BarEntry) -> String {
        let n = clicks(e.bundleID)
        if n >= 3 { return tr("oft benutzt") }
        if Self.rarelyUsed.contains(where: { e.bundleID.lowercased().hasPrefix($0) }) { return tr("Hintergrund-Helfer") }
        return autoPlacement(e) == .menu ? tr("seit 7 Tagen nicht angeklickt") : tr("Standard")
    }

    private func installClickMonitor() {
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] ev in
            guard let self, !self.busy, let primary = NSScreen.screens.first else { return }
            let p = ev.locationInWindow   // bei globalen Ereignissen: Bildschirmkoordinaten
            let y = primary.frame.maxY - p.y
            guard y >= 0, y < 34 else { return }
            DispatchQueue.main.async {
                if let e = self.snapshot().entries.first(where: { $0.frame.map { $0.insetBy(dx: -2, dy: -4).contains(CGPoint(x: p.x, y: y)) } ?? false }) {
                    self.recordClick(e.bundleID)
                }
            }
        }
    }

    // MARK: Platzhalter anpassen (ohne Mausbewegung)

    /// Wächst oder schrumpft den Platzhalter, bis alle selten genutzten Symbole ausgeblendet und alle wichtigen sichtbar sind.
    func fit(iterations: Int = 14) {
        guard enabled, !busy, !fitting else { refresh(); return }
        let pill = usingPill
        if pill, !SpacerPill.isActive { SpacerPill.set(width: Double(storedLength)) }   // vom System beendet → neu
        guard pill || spacerItem != nil else { refresh(); return }
        fitting = true
        func step(_ left: Int) {
            let s = snapshot()
            entries = s.entries
            guard !s.expanded, left > 0 else { fitting = false; return }
            let visibleMenu = s.entries.filter { !$0.hidden && placement($0) == .menu }
            let hiddenTop = s.entries.filter { $0.hidden && placement($0) == .top }
            let length = spacerLength
            var delta: CGFloat = 0
            if pill {
                // Die Pill liegt links von allem – jedes sichtbare seltene Symbol lässt sich wegschieben.
                if !visibleMenu.isEmpty { delta = visibleMenu.reduce(0) { $0 + ($1.frame?.width ?? 0) + 8 } }
                else if (!hiddenTop.isEmpty || s.main == nil), length > 1 { delta = -min(length - 1, CGFloat(max(1, hiddenTop.count)) * 40) }
            } else if let sp = s.spacer {
                // Nur Symbole links vom Platzhalter lassen sich so ausblenden – rechts davon hilft nur Neu-Anordnen.
                let pushable = visibleMenu.filter { ($0.frame?.maxX ?? 0) <= sp.1.minX + 1 }
                if !pushable.isEmpty { delta = pushable.reduce(0) { $0 + ($1.frame?.width ?? 0) + 8 } }
                else if !hiddenTop.isEmpty, length > 1 { delta = -min(length - 1, CGFloat(hiddenTop.count) * 40) }
            } else if length > 1 {
                delta = -min(length - 1, 40)  // Platzhalter selbst verdrängt → kleiner
            }
            guard delta != 0 else { fitting = false; return }
            setSpacerLength(length + delta)
            DispatchQueue.main.asyncAfter(deadline: .now() + (pill ? 1.4 : 0.35)) { step(left - 1) }
        }
        step(iterations)
    }

    // MARK: Neu anordnen (⌘-Ziehen simulieren)

    /// Ordnet die Symbole: Notch-Island-Menü ganz rechts, davor die wichtigen, davor der Platzhalter, ganz links die seltenen.
    func arrange(completion: ((String) -> Void)? = nil) {
        guard !busy else { return }
        guard AXIsProcessTrusted() else { completion?(tr("Bedienungshilfen-Freigabe fehlt")); return }
        guard available else { completion?(tr("Benötigt macOS 27")); return }
        let pill = pillMode
        if spacerItem == nil { createSpacer() }
        busy = true
        if usingPill { SpacerPill.set(width: 1) }
        setSpacer(18, store: false)   // Platz freigeben und greifbar machen
        var plan: [(String, (Snapshot) -> (CGPoint, CGFloat)?)] = []
        let tops = snapshot().entries.filter { placement($0) == .top }.map(\.bundleID)

        // Ziel (links → rechts): [seltene … | macOS-Pfeil] [Platzhalter] [Ausklapp-Menü] [wichtige …] [System]
        // 1. wichtige Symbole – in ihrer bisherigen Reihenfolge – ganz nach rechts
        for (i, b) in tops.enumerated() {
            plan.append((b, { s in
                guard let f = s.entries.first(where: { $0.bundleID == b })?.frame,
                      let last = s.entries.compactMap(\.frame).map(\.maxX).max() else { return nil }
                // Rechts davon nur noch spätere wichtige? Dann liegt es schon richtig.
                let right = s.entries.filter { ($0.frame?.minX ?? -1) > f.minX }
                if right.allSatisfy({ (tops.firstIndex(of: $0.bundleID) ?? -1) > i }) { return nil }
                return (CGPoint(x: f.midX, y: f.midY), last - 3)
            }))
        }
        // Mit Pill: macOS-Pfeil steht direkt vor den wichtigen, das Notch-Island-Menü ganz rechts
        if pill {
            plan.append(("main", { s in
                guard let m = s.main?.1, let last = s.entries.compactMap(\.frame).map(\.maxX).max(), last > m.maxX else { return nil }
                return (CGPoint(x: m.midX, y: m.midY), last - 3)
            }))
        }
        // 2. Ausklapp-Menü direkt vor das erste wichtige Symbol
        if !pill { plan.append(("main", { s in
            guard let m = s.main?.1, let first = s.entries.first(where: { !$0.hidden && tops.contains($0.bundleID) })?.frame else { return nil }
            let between = s.entries.filter { ($0.frame?.minX ?? -1) > m.minX && ($0.frame?.maxX ?? 9999) <= first.minX + 1 }
            if m.maxX <= first.minX + 1, between.isEmpty { return nil }
            return (CGPoint(x: m.midX, y: m.midY), first.minX + 3)
        })) }
        // Mit Pill: Platzhalter (für den Ruhezustand) direkt hinter den macOS-Pfeil, vor das erste wichtige Symbol
        if pill { plan.append(("spacer", { s in
            guard let sp = s.spacer?.1, let first = s.entries.first(where: { !$0.hidden && tops.contains($0.bundleID) })?.frame ?? s.main?.1 else { return nil }
            let between = s.entries.filter { ($0.frame?.minX ?? -1) > sp.minX && ($0.frame?.maxX ?? 9999) <= first.minX + 1 }
            if sp.maxX <= first.minX + 1, between.isEmpty { return nil }
            return (CGPoint(x: sp.midX, y: sp.midY), first.minX + 3)
        })) }
        // 3. Platzhalter direkt vor das Ausklapp-Menü
        if !pill { plan.append(("spacer", { s in
            guard let sp = s.spacer?.1, let m = s.main?.1 else { return nil }
            let between = s.entries.filter { ($0.frame?.minX ?? -1) > sp.minX && ($0.frame?.maxX ?? 9999) <= m.minX + 1 }
            if sp.maxX <= m.minX + 1, between.isEmpty { return nil }
            return (CGPoint(x: sp.midX, y: sp.midY), m.minX + 3)
        })) }

        var moved = 0
        func run(_ i: Int) {
            guard i < plan.count else {
                setExpanded(false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.busy = false
                    if pill { self.switchTo(pill: self.usingPill) } else { self.setSpacer(self.storedLength, store: false) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.fit() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        let s = self.snapshot()
                        let hidden = s.entries.filter(\.hidden).count
                        let msg = tr("\(moved) Symbole verschoben · \(hidden) im Notch-Island-Menü")
                        self.lastMessage = msg
                        completion?(msg)
                    }
                }
                return
            }
            // Ausgeblendete Symbole lassen sich nur ziehen, solange der Überlauf aufgeklappt ist.
            setExpanded(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                let s = self.snapshot()
                guard let (from, toX) = plan[i].1(s), abs(from.x - toX) > 4 else { run(i + 1); return }
                moved += 1
                self.move(from: from, toX: toX) { run(i + 1) }
            }
        }
        run(0)
    }

    func setExpanded(_ on: Bool) {
        let s = snapshot()
        guard let ind = s.indicator, s.expanded != on else { return }
        AXUIElementPerformAction(ind, kAXPressAction as CFString)
    }

    /// Zieht ein Symbol mit gedrückter ⌘-Taste an Position x (globale Koordinaten, Ursprung oben links).
    func move(from start: CGPoint, toX x: CGFloat, completion: (() -> Void)? = nil) {
        let saved = CGEvent(source: nil)?.location ?? start
        let src = CGEventSource(stateID: .hidSystemState)
        let y = start.y
        func post(_ type: CGEventType, _ p: CGPoint) {
            guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            e.flags = .maskCommand
            e.post(tap: .cghidEventTap)
        }
        let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: true); cmdDown?.flags = .maskCommand
        cmdDown?.post(tap: .cghidEventTap)
        post(.mouseMoved, start)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            post(.leftMouseDown, start)
            let steps = 12
            for i in 1...steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 + Double(i) * 0.03) {
                    let t = CGFloat(i) / CGFloat(steps)
                    post(.leftMouseDragged, CGPoint(x: start.x + (x - start.x) * t, y: y))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 + Double(steps) * 0.03 + 0.15) {
                post(.leftMouseUp, CGPoint(x: x, y: y))
                let up = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: false); up?.post(tap: .cghidEventTap)
                CGWarpMouseCursorPosition(saved)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { completion?() }
            }
        }
    }

    // MARK: Ausgeblendetes Symbol öffnen

    func open(_ bundleID: String) {
        let s = snapshot()
        if let e = s.entries.first(where: { $0.bundleID == bundleID }), let f = e.frame {
            click(f); return
        }
        weExpanded = !s.expanded
        setExpanded(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard let e = self.snapshot().entries.first(where: { $0.bundleID == bundleID }), let f = e.frame else {
                if self.weExpanded { self.weExpanded = false; self.setExpanded(false) }
                return
            }
            self.click(f)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.collapseWhenMenuCloses(polls: 0, quiet: 0) }
        }
    }

    /// Echter Klick auf das Symbol (AXPress öffnet die Menüs vieler Apps nicht). Die Insel lässt ihn dabei durch.
    private func click(_ f: CGRect) {
        busy = true
        let p = CGPoint(x: f.midX, y: f.midY)
        let saved = CGEvent(source: nil)?.location ?? p
        let src = CGEventSource(stateID: .hidSystemState)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            CGWarpMouseCursorPosition(saved)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.busy = false }
        }
    }

    /// Klappt den macOS-Überlauf wieder zu, sobald das geöffnete Menü geschlossen ist.
    private func collapseWhenMenuCloses(polls: Int, quiet: Int) {
        guard weExpanded else { return }
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let open = list.contains {
            let layer = $0[kCGWindowLayer as String] as? Int ?? 0
            let b = $0[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            return layer >= menuLevel - 1 && layer < 1000 && (b["Y"] ?? 99) < 60 && (b["Height"] ?? 0) > 20
        }
        let q = open ? 0 : quiet + 1
        if q >= 2 || polls > 300 {
            weExpanded = false
            setExpanded(false)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.collapseWhenMenuCloses(polls: polls + 1, quiet: q) }
    }

    func menuWindowsDebug() -> String {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w -> String? in
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard layer > 20 && layer < 1000 else { return nil }
            let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            return "L\(layer) \(w[kCGWindowOwnerName as String] ?? "?") \(Int(b["X"] ?? 0)),\(Int(b["Y"] ?? 0)) \(Int(b["Width"] ?? 0))x\(Int(b["Height"] ?? 0))"
        }.joined(separator: "\n")
    }

    // MARK: Platz neben der Notch (für die Blase der Insel)

    private var limitTimer: Timer?

    func startLimits() {
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.updateLimits() }
        RunLoop.main.add(t, forMode: .common)
        limitTimer = t
        updateLimits()
    }

    private func updateLimits() {
        guard AXIsProcessTrusted(), !busy else { return }
        let m = IslandModel.shared
        if case .compact = m.presentation {} else if m.menuBarRightLimit != nil { return }   // nur rechnen, wenn es gebraucht wird
        let right = available ? snapshot().firstVisibleX : nil
        var left: CGFloat?
        if let app = NSWorkspace.shared.frontmostApplication {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            if let bar = Self.attr(el, kAXMenuBarAttribute) {
                left = Self.children(bar as! AXUIElement).compactMap { Self.frame($0) }.map(\.maxX).max()
            }
        }
        if m.menuBarRightLimit != right { m.menuBarRightLimit = right }
        if m.menuBarLeftLimit != left { m.menuBarLeftLimit = left }
    }

    // MARK: Diagnose

    func describe() -> String {
        let s = snapshot()
        var out = "Überlauf: \(s.indicatorFrame.map { "\(Int($0.minX))" } ?? "–") offen=\(s.expanded) · Menü \(s.main.map { "\(Int($0.1.minX))" } ?? "versteckt") · Platzhalter \(s.spacer.map { "\(Int($0.1.minX))+\(Int($0.1.width))" } ?? "versteckt") (Länge \(Int(spacerLength))) · Pill=\(pillMode)/\(usingPill ? "an" : "aus") · aktiv=\(enabled)\n"
        out += s.entries.map { "\($0.frame.map { "\(Int($0.minX))+\(Int($0.width))" } ?? "versteckt") \($0.name) [\($0.bundleID)] → \(placement($0).rawValue) (\(reason($0)), \(clicks($0.bundleID)) Klicks)" }.joined(separator: "\n")
        return out
    }
}
