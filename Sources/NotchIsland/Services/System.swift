import AppKit
import SwiftUI
import IOKit
import IOKit.ps
import IOBluetooth
import EventKit
import ApplicationServices

// MARK: - Bedienungshilfen (Accessibility)

enum AX {
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }
    static func string(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) as? String }
    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }
    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
}

// MARK: - Akku

final class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()

    @Published private(set) var level: Double = 1
    @Published private(set) var isCharging = false
    @Published private(set) var onAC = false
    @Published private(set) var hasBattery = false
    @Published private(set) var minutesLeft: Int?
    @Published private(set) var details: BatteryDetails?
    /// Von macOS selbst berechnete maximale Kapazität (%), alle 30 Minuten aktualisiert
    private var systemHealth: Int?
    private var systemHealthAt = Date.distantPast

    /// Liest „Maximale Kapazität“ so, wie macOS sie anzeigt (`system_profiler SPPowerDataType -json`).
    /// macOS rechnet anders als die Rohwerte des Akkus (z. B. 100 % statt 94 %) – damit stimmt die Insel mit den Einstellungen überein.
    private func refreshSystemHealth() {
        guard Date().timeIntervalSince(systemHealthAt) > 1800 else { return }
        systemHealthAt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPPowerDataType", "-json"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = obj["SPPowerDataType"] as? [[String: Any]] else { return }
            var percent: Int?
            for item in items {
                if let h = item["sppower_battery_health_info"] as? [String: Any],
                   let s = h["sppower_battery_health_maximum_capacity"] as? String {
                    percent = Int(s.filter(\.isNumber))
                }
            }
            DispatchQueue.main.async {
                guard let self, let percent, percent > 0, percent <= 100 else { return }
                self.systemHealth = percent
                if var d = self.details { d.systemHealthPercent = percent; self.details = d }
            }
        }
    }

    /// Werte direkt vom Akku-Controller (wie coconutBattery)
    struct BatteryDetails: Equatable {
        var watts: Double          // + lädt, − entlädt
        var volts: Double
        var amps: Double
        var currentMAh: Int
        var maxMAh: Int
        var designMAh: Int
        var cycles: Int
        var temperature: Double?   // °C
        var adapterWatts: Int?
        /// Nennkapazität – daraus berechnet macOS die „Maximale Kapazität“ in den Systemeinstellungen
        var nominalMAh: Int = 0
        /// Gesamtverbrauch des Macs in Watt (aus der Strom-Telemetrie), falls verfügbar
        var systemWatts: Double?
        /// Lädt der Akku laut Lade-Controller wirklich?
        var chargingHW = false
        /// Grund, warum nicht geladen wird (≠ 0: z. B. Ladelimit/optimiertes Laden)
        var notChargingReason = 0
        /// „Maximale Kapazität“ genau wie in Systemeinstellungen › Batterie (aus system_profiler)
        var systemHealthPercent: Int?
        var health: Double {
            if let p = systemHealthPercent { return Double(p) / 100 }
            guard designMAh > 0 else { return 0 }
            let base = nominalMAh > 0 ? nominalMAh : maxMAh
            return min(1, Double(base) / Double(designMAh))
        }
        /// Minuten bis 80 % (nur beim Laden, solange unter 80 %)
        var minutesTo80: Int? {
            guard amps > 0.05, maxMAh > 0 else { return nil }
            let target = Double(maxMAh) * 0.8
            let missing = target - Double(currentMAh)
            guard missing > 0 else { return nil }
            return Int((missing / (amps * 1000) * 60).rounded(.up))
        }
        var aboveOrAt80: Bool { maxMAh > 0 && Double(currentMAh) >= Double(maxMAh) * 0.8 }
    }

    private var detailTimer: Timer?
    private var source: CFRunLoopSource?
    private var started = false
    private var warned: Set<Int> = []

    func start() {
        read()
        readDetails()
        detailTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.readDetails() }
        started = true
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<BatteryMonitor>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { me.read() }
        }, ctx)?.takeRetainedValue() {
            source = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
    }

    var statusText: String {
        if !hasBattery { return tr("Netzbetrieb") }
        if onAC && level >= 0.995 { return tr("Vollständig geladen") }
        if onAC { return isCharging ? (minutesLeft.map { tr("Lädt · voll in \(Self.hm($0))") } ?? tr("Lädt")) : tr("Am Netzteil, lädt nicht") }
        return minutesLeft.map { tr("Noch etwa \(Self.hm($0))") } ?? tr("Akkubetrieb")
    }

    func readDetails() {
        DispatchQueue.global(qos: .utility).async {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            guard service != 0 else { return }
            defer { IOObjectRelease(service) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let d = props?.takeRetainedValue() as? [String: Any] else { return }
            let bd = d["BatteryData"] as? [String: Any] ?? [:]
            func int(_ k: String) -> Int? { (d[k] as? NSNumber)?.intValue ?? (bd[k] as? NSNumber)?.intValue }
            func bdInt(_ k: String) -> Int? { (bd[k] as? NSNumber)?.intValue }
            let mv = Double(int("Voltage") ?? int("AppleRawBatteryVoltage") ?? 0)
            let rawAmp = (d["InstantAmperage"] as? NSNumber ?? d["Amperage"] as? NSNumber)?.int64Value ?? 0
            let ma = Double(Int16(truncatingIfNeeded: rawAmp))
            // mAh-Werte: ältere Macs direkt, neuere (Apple Silicon) im Unterverzeichnis "BatteryData"
            let cur = int("AppleRawCurrentCapacity") ?? bdInt("RemainingCapacity") ?? 0
            let max = int("AppleRawMaxCapacity") ?? bdInt("FullChargeCapacity") ?? bdInt("NominalChargeCapacity") ?? 0
            let design = (d["DesignCapacity"] as? NSNumber)?.intValue ?? bdInt("DesignCapacity") ?? 0
            let temp = (int("Temperature") ?? int("VirtualTemperature")).flatMap { $0 > 0 ? Double($0) / 100 : nil }
            var adapter: Int?
            if let ad = d["AdapterDetails"] as? [String: Any], let w = (ad["Watts"] as? NSNumber)?.intValue, w > 0 { adapter = w }
            var det = BatteryDetails(watts: mv * ma / 1_000_000, volts: mv / 1000, amps: ma / 1000,
                                     currentMAh: cur, maxMAh: max, designMAh: design, cycles: int("CycleCount") ?? 0,
                                     temperature: temp, adapterWatts: adapter)
            det.nominalMAh = bdInt("NominalChargeCapacity") ?? int("NominalChargeCapacity") ?? 0
            if let tel = d["PowerTelemetryData"] as? [String: Any], let load = (tel["SystemLoad"] as? NSNumber)?.doubleValue, load > 0 {
                det.systemWatts = load / 1000
            }
            let charger = d["ChargerData"] as? [String: Any] ?? [:]
            det.chargingHW = ((d["IsCharging"] as? NSNumber)?.boolValue ?? (charger["IsCharging"] as? NSNumber)?.boolValue) ?? (ma > 0)
            det.notChargingReason = (charger["NotChargingReason"] as? NSNumber)?.intValue ?? 0
            DispatchQueue.main.async {
                var det = det
                det.systemHealthPercent = self.systemHealth
                self.refreshSystemHealth()
                if self.details != det { self.details = det }
            }
        }
    }

    private static func hm(_ m: Int) -> String { m >= 60 ? tr("\(m / 60) Std \(m % 60) Min") : tr("\(m) Min") }

    private func read() {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            guard (d["Type"] as? String) == "InternalBattery" else { continue }
            let cur = d["Current Capacity"] as? Int ?? 100
            let max = d["Max Capacity"] as? Int ?? 100
            let newLevel = Double(cur) / Double(Swift.max(1, max))
            let newAC = (d["Power Source State"] as? String) == "AC Power"
            let charging = d["Is Charging"] as? Bool ?? false
            let tte = d["Time to Empty"] as? Int ?? -1
            let ttf = d["Time to Full Charge"] as? Int ?? -1
            let wasAC = onAC
            hasBattery = true
            level = newLevel
            isCharging = charging
            onAC = newAC
            let m = newAC ? ttf : tte
            minutesLeft = m > 0 ? m : nil

            guard started, Prefs.on(Prefs.showBattery) else { continue }
            if newAC && !wasAC {
                warned = []
                IslandModel.shared.show(Toast(symbol: "bolt.fill", tint: .green, title: tr("Lädt"),
                                              subtitle: newLevel >= 0.995 ? tr("Vollständig geladen") : nil,
                                              trailing: .battery(newLevel, charging: true), duration: 3))
            } else if !newAC {
                for threshold in [20, 10, 5] where Int((newLevel * 100).rounded()) <= threshold && !warned.contains(threshold) {
                    warned.insert(threshold)
                    IslandModel.shared.show(Toast(symbol: "battery.25", tint: .red, title: tr("Akku schwach"),
                                                  subtitle: tr("Noch \(threshold) % verbleibend"),
                                                  trailing: .battery(newLevel, charging: false), duration: 5))
                    break
                }
            }
        }
    }
}

// MARK: - Bluetooth (AirPods & Co.)

struct BTDevice: Identifiable, Equatable {
    var id: String
    var name: String
    var battery: Int?
    var symbol: String
}

final class BluetoothMonitor: NSObject, ObservableObject {
    static let shared = BluetoothMonitor()
    @Published private(set) var devices: [BTDevice] = []
    private var connectNote: IOBluetoothUserNotification?
    private var startedAt = Date()

    func start() {
        startedAt = Date()
        connectNote = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(didConnect(_:device:)))
        refresh()
    }

    /// Wann pro Gerät zuletzt ein Hinweis kam bzw. es getrennt wurde – gegen Mehrfach-Meldungen
    /// (AirPods melden sich oft 3× hintereinander, manche Geräte verbinden sich alle paar Minuten kurz neu).
    private var lastShown: [String: Date] = [:]
    private var lastDisconnect: [String: Date] = [:]

    @objc private func didConnect(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        device.register(forDisconnectNotification: self, selector: #selector(didDisconnect(_:device:)))
        refresh()
        guard Date().timeIntervalSince(startedAt) > 4, Prefs.on(Prefs.showBluetooth) else { return }
        // Geräte ohne Namen (z. B. Hintergrund-Verbindungen) nicht melden
        guard let name = device.name, !name.isEmpty else { return }
        let id = device.addressString ?? name
        let now = Date()
        // Gleiches Gerät: höchstens alle 10 Minuten, und nur wenn es wirklich länger als 30 s weg war
        if let l = lastShown[id], now.timeIntervalSince(l) < 600 { return }
        // Uhren, Mäuse und Tastaturen verbinden sich ständig von selbst neu – erst nach einer Stunde Pause wieder melden
        let audio = device.deviceClassMajor == kBluetoothDeviceClassMajorAudio
        if let d = lastDisconnect[id], now.timeIntervalSince(d) < (audio ? 30 : 3600) { return }
        lastShown[id] = now
        // Akkustand braucht kurz, bis er gemeldet wird
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, device.isConnected() else { return }
            self.refresh()
            let d = Self.make(device)
            IslandModel.shared.show(Toast(symbol: d.symbol, tint: .white, title: d.name, subtitle: tr("Verbunden"),
                                          trailing: d.battery.map { .ring(Double($0) / 100) } ?? .check, duration: 3.5))
        }
    }

    @objc private func didDisconnect(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        note.unregister()
        lastDisconnect[device.addressString ?? device.name ?? "?"] = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
    }

    func refresh() {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let list = paired.filter { $0.isConnected() }.map(Self.make)
        if list != devices { devices = list }
    }

    static func make(_ d: IOBluetoothDevice) -> BTDevice {
        let name = d.name ?? tr("Bluetooth-Gerät")
        return BTDevice(id: d.addressString ?? name, name: name, battery: battery(d), symbol: symbol(for: name))
    }

    private static func battery(_ d: IOBluetoothDevice) -> Int? {
        for key in ["batteryPercentCombined", "batteryPercentSingle", "batteryPercentLeft", "batteryPercentRight"] {
            if d.responds(to: NSSelectorFromString(key)), let n = d.value(forKey: key) as? NSNumber, n.intValue > 0 {
                return n.intValue
            }
        }
        return nil
    }

    static func symbol(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        if n.contains("beats") { return "beats.headphones" }
        if n.contains("keyboard") || n.contains("tastatur") { return "keyboard" }
        if n.contains("mouse") || n.contains("maus") { return "magicmouse" }
        if n.contains("trackpad") { return "rectangle.and.hand.point.up.left" }
        if n.contains("controller") || n.contains("dualsense") || n.contains("xbox") { return "gamecontroller.fill" }
        if n.contains("speaker") || n.contains("box") || n.contains("boom") || n.contains("jbl") { return "hifispeaker.fill" }
        return "headphones"
    }
}

// MARK: - Kalender

final class CalendarService: ObservableObject {
    static let shared = CalendarService()
    let store = EKEventStore()
    @Published private(set) var authorized = false
    /// Termine der nächsten 36 Stunden – aus den Apple-Kalendern oder (optional) aus dem Semester-Planer
    @Published private(set) var events: [AgendaEvent] = []
    /// Agenda der nächsten 7 Tage (auch ganztägig) für den Kalender-/Semester-Planer-Tab
    @Published private(set) var agenda: [AgendaEvent] = []
    /// Offene Fristen/Todos aus dem Semester-Planer (nur wenn er als Quelle gewählt ist)
    @Published private(set) var tasks: [AgendaTask] = []
    private var timer: Timer?
    private var plannerStamp: Date?
    private var plannerLoadedAt = Date.distantPast

    /// Ein Termin, egal woher
    struct AgendaEvent: Identifiable, Equatable {
        let id: String
        var title: String
        var start: Date
        var end: Date
        var color: NSColor
        var location: String?
        var joinURL: URL?
        var tag: String?
        var symbol: String?
        var allDay = false
    }

    /// Eine fällige Aufgabe/Frist (Semester-Planer)
    struct AgendaTask: Identifiable, Equatable {
        let id: String
        var title: String
        var due: Date
        var allDay: Bool
        var color: NSColor
        var symbol: String
        var tag: String?
    }

    enum Source: String { case calendar, semesterplaner }

    /// Gewählte Quelle – der Semester-Planer nur, wenn er auch installiert ist (sonst immer Kalender)
    var source: Source {
        let s = Source(rawValue: UserDefaults.standard.string(forKey: Prefs.calendarSource) ?? "") ?? .calendar
        return s == .semesterplaner && SemesterPlaner.isInstalled ? .semesterplaner : .calendar
    }

    /// Kann „Als Nächstes“ Termine zeigen? (Kalender: Freigabe nötig, Semester-Planer: nicht)
    var ready: Bool { source == .semesterplaner || authorized }

    func start() {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.refresh()
        }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let src = self.source.rawValue + "|\(Self.wanted)"
            if src != self.lastSource {
                self.lastSource = src
                self.plannerStamp = nil
                self.objectWillChange.send()   // Tab-Titel/-Symbol hängen an der Quelle
                IslandModel.shared.objectWillChange.send()
                self.activateSource()
            }
        }
        lastSource = source.rawValue + "|\(Self.wanted)"
        activateSource()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
    }
    private var lastSource = ""

    /// Werden Termine überhaupt gebraucht? (Live-Aktivität, „Als Nächstes“ oder der Kalender-Tab)
    static var wanted: Bool {
        Prefs.on(Prefs.showCalendar) || Prefs.on(Prefs.showReminders) || IslandModel.shared.isVisible(.agenda)
    }

    private func activateSource() {
        guard Self.wanted else { return }
        if source == .calendar {
            let status = EKEventStore.authorizationStatus(for: .event)
            if status == .fullAccess {
                authorized = true
            } else if status == .notDetermined && UserDefaults.standard.bool(forKey: "setupDone") {
                requestAccess()
            }
        }
        refresh()
    }

    func requestAccess() {
        store.requestFullAccessToEvents { granted, _ in
            DispatchQueue.main.async {
                self.authorized = granted
                self.refresh()
                if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    func refresh() {
        let now = Date()
        guard Self.wanted else {
            if !events.isEmpty { events = [] }
            if !agenda.isEmpty { agenda = [] }
            if !tasks.isEmpty { tasks = [] }
            return
        }
        if source == .semesterplaner {
            // Nur neu einlesen, wenn sich die Datei geändert hat – sonst nur Vergangenes aussortieren
            let stamp = [SemesterPlaner.dataFile, SemesterPlaner.externalFile]
                .compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate]) as? Date }.max()
            // … und spätestens alle 15 Minuten, sonst rücken bei unveränderter Datei keine neuen Tage nach
            if stamp != plannerStamp || stamp == nil || now.timeIntervalSince(plannerLoadedAt) > 900 {
                plannerStamp = stamp
                plannerLoadedAt = now
                DispatchQueue.global(qos: .utility).async {
                    let r = SemesterPlaner.load(now: now)
                    DispatchQueue.main.async {
                        guard self.source == .semesterplaner else { return }
                        if r.events != self.events { self.events = r.events }
                        if r.agenda != self.agenda { self.agenda = r.agenda }
                        if r.tasks != self.tasks { self.tasks = r.tasks }
                    }
                }
            } else {
                let ev = events.filter { $0.end > now }
                if ev != events { events = ev }
                let ag = agenda.filter { $0.allDay ? $0.end > Calendar.current.startOfDay(for: now) : $0.end > now }
                if ag != agenda { agenda = ag }
            }
            return
        }
        if !tasks.isEmpty { tasks = [] }
        // Freigabe kann jederzeit in den Systemeinstellungen erteilt oder entzogen werden
        let granted = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        if granted != authorized { authorized = granted }
        guard authorized else {
            if !events.isEmpty { events = [] }
            if !agenda.isEmpty { agenda = [] }
            return
        }
        let today = Calendar.current.startOfDay(for: now)
        let pred = store.predicateForEvents(withStart: today, end: now.addingTimeInterval(7 * 86400), calendars: nil)
        let all = store.events(matching: pred)
            .filter { $0.status != .canceled && ($0.isAllDay ? $0.endDate > today : $0.endDate > now) }
            .sorted { ($0.startDate, $0.isAllDay ? 0 : 1) < ($1.startDate, $1.isAllDay ? 0 : 1) }
            .map { e in
                AgendaEvent(id: (e.eventIdentifier ?? UUID().uuidString) + "|\(e.startDate.timeIntervalSince1970)",
                            title: e.title ?? tr("Termin"),
                            start: e.startDate, end: e.endDate, color: e.calendar?.color ?? .systemRed,
                            location: (e.location?.isEmpty == false) ? e.location : nil,
                            joinURL: Self.findJoinURL(in: [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }),
                            tag: e.calendar?.title, symbol: nil, allDay: e.isAllDay)
            }
        if all != agenda { agenda = all }
        let horizon = now.addingTimeInterval(36 * 3600)
        let list = Prefs.on(Prefs.showCalendar) ? all.filter { !$0.allDay && $0.start < horizon } : []
        if list != events { events = list }
    }

    /// Nächster Termin. Läuft gerade ein langer (Arbeit, Vorlesung), hat ein in Kürze beginnender Vorrang.
    var next: AgendaEvent? { Self.next(in: events, now: Date()) }

    static func next(in events: [AgendaEvent], now: Date) -> AgendaEvent? {
        events.first { $0.start > now && $0.start.timeIntervalSince(now) < 45 * 60 } ?? events.first
    }

    /// Nächste offene Aufgabe aus dem Semester-Planer (überfällige zuerst)
    var nextTask: AgendaTask? { tasks.first }

    var soon: AgendaEvent? {
        let now = Date()
        let near = events.filter { abs($0.start.timeIntervalSince(now) - 5 * 60) < 10 * 60 }   // 5 min vorbei … in 15 min
        return near.first { $0.start > now } ?? near.first
    }

    static func shortCountdown(to d: Date, now: Date) -> String {
        let m = Int((d.timeIntervalSince(now) / 60).rounded(.up))
        if m <= 0 { return tr("Jetzt") }
        return tr("in \(m) Min")
    }

    static func describe(_ e: AgendaEvent, now: Date) -> String {
        let tf = DateFormatter()
        tf.locale = Loc.locale
        tf.dateFormat = "HH:mm"
        let start = tf.string(from: e.start), end = tf.string(from: e.end)
        if e.start <= now { return tr("Läuft · bis \(end)") }
        let cal = Calendar.current
        var day = cal.isDateInToday(e.start) ? tr("Heute") : (cal.isDateInTomorrow(e.start) ? tr("Morgen") : "")
        if day.isEmpty {
            let df = DateFormatter()
            df.locale = Loc.locale
            df.setLocalizedDateFormatFromTemplate("EEE")
            day = df.string(from: e.start)
        }
        let mins = Int(e.start.timeIntervalSince(now) / 60)
        let rel = mins < 60 ? tr(" · in \(Swift.max(1, mins)) Min") : ""
        return "\(day) \(start)–\(end)\(rel)".trimmingCharacters(in: .whitespaces)
    }

    static func describe(_ t: AgendaTask, now: Date) -> String {
        let cal = Calendar.current
        let tf = DateFormatter()
        tf.locale = Loc.locale
        tf.dateFormat = "HH:mm"
        var when: String
        if t.due < now && !(t.allDay && cal.isDateInToday(t.due)) {
            when = tr("Überfällig")
        } else if cal.isDateInToday(t.due) {
            when = t.allDay ? tr("Heute") : tr("Heute") + " " + tf.string(from: t.due)
        } else if cal.isDateInTomorrow(t.due) {
            when = t.allDay ? tr("Morgen") : tr("Morgen") + " " + tf.string(from: t.due)
        } else {
            let df = DateFormatter()
            df.locale = Loc.locale
            df.setLocalizedDateFormatFromTemplate("EEE d. MMM")
            when = df.string(from: t.due)
        }
        return [t.tag, when].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Klick auf einen Termin: Semester-Planer (wenn gewählt), sonst Notion Calendar, falls installiert, sonst Apple Kalender.
    static let notionCalendarBundle = "com.cron.electron"

    static func openCalendarApp() {
        if shared.source == .semesterplaner, SemesterPlaner.appURL != nil {
            SemesterPlaner.open()
            return
        }
        let id = notionCalendarBundle
        if !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
            || NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil {
            AppInfo.activate(id)
        } else {
            AppInfo.activate("com.apple.iCal")
        }
    }

    static func joinURL(_ e: AgendaEvent) -> URL? { e.joinURL }

    static func findJoinURL(in texts: [String]) -> URL? {
        let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "webex.com", "facetime.apple.com", "whereby.com", "discord.gg"]
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for t in texts {
            for m in det.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                if let u = m.url, let h = u.host, hosts.contains(where: { h.contains($0) }) { return u }
            }
        }
        return nil
    }
}

// MARK: - Downloads

final class DownloadMonitor: ObservableObject {
    struct DL: Identifiable, Equatable {
        let id: String
        let name: String
        var bytes: Int64
        var total: Int64?
        var progress: Double? {
            guard let total, total > 0 else { return nil }
            return min(1, Double(bytes) / Double(total))
        }
    }

    static let shared = DownloadMonitor()
    @Published private(set) var active: [DL] = []
    private let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    private var timer: Timer?
    private let queue = DispatchQueue(label: "notch.downloads", qos: .utility)
    private var busy = false

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        guard Prefs.on(Prefs.showDownloads) else {
            if !active.isEmpty { active = [] }
            return
        }
        guard !busy else { return }
        busy = true
        let dir = self.dir
        queue.async { [weak self] in
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            var found: [DL] = []
            for n in names where !n.hasPrefix(".") {
                let url = dir.appendingPathComponent(n)
                switch url.pathExtension.lowercased() {
                case "crdownload", "part", "partial":
                    let attrs = try? fm.attributesOfItem(atPath: url.path)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    var name = url.deletingPathExtension().lastPathComponent
                    if name.hasPrefix("Unconfirmed ") { name = "Download" }
                    found.append(DL(id: url.path, name: name, bytes: size, total: nil))
                case "download":
                    let plist = url.appendingPathComponent("Info.plist")
                    var bytes: Int64 = 0
                    var total: Int64?
                    var name = url.deletingPathExtension().lastPathComponent
                    if let d = NSDictionary(contentsOf: plist) {
                        bytes = (d["DownloadEntryProgressBytesSoFar"] as? NSNumber)?.int64Value ?? 0
                        total = (d["DownloadEntryProgressTotalToLoad"] as? NSNumber)?.int64Value
                        if let p = d["DownloadEntryPath"] as? String { name = (p as NSString).lastPathComponent }
                    }
                    found.append(DL(id: url.path, name: name, bytes: bytes, total: total))
                default:
                    continue
                }
            }
            DispatchQueue.main.async { self?.apply(found) }
        }
    }

    private func apply(_ found: [DL]) {
        busy = false
        let finished = active.filter { old in !found.contains { $0.id == old.id } }
        if found != active { active = found }
        for f in finished {
            let final = dir.appendingPathComponent(f.name)
            guard FileManager.default.fileExists(atPath: final.path) else { continue }
            if Prefs.on(Prefs.downloadsToShelf) { ShelfStore.shared.importCopies([final]) }
            IslandModel.shared.show(Toast(image: NSWorkspace.shared.icon(forFile: final.path), tint: .blue,
                                          title: tr("Download abgeschlossen"), subtitle: f.name, trailing: .check, duration: 4,
                                          onTap: { NSWorkspace.shared.activateFileViewerSelecting([final]) }))
        }
    }
}

// MARK: - Zwischenablage-Verlauf

final class ClipboardHistory: ObservableObject {
    struct Clip: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var date: Date
    }

    static let shared = ClipboardHistory()
    @Published private(set) var items: [Clip] = []
    private var lastCount = NSPasteboard.general.changeCount
    private var timer: Timer?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in self?.check() }
    }

    private func check() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastCount else { return }
        lastCount = pb.changeCount
        guard Prefs.on(Prefs.clipboardHistory) else { return }
        let types = pb.types ?? []
        if types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            || types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) { return }
        guard let s = pb.string(forType: .string), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let i = items.firstIndex(where: { $0.text == s }) {
            var c = items.remove(at: i)
            c.date = Date()
            items.insert(c, at: 0)
        } else {
            items.insert(Clip(text: s, date: Date()), at: 0)
        }
        if items.count > 30 { items.removeLast(items.count - 30) }
    }

    /// Text in die Zwischenablage legen, ohne einen neuen Verlaufseintrag zu erzeugen.
    func copy(_ c: Clip) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(c.text, forType: .string)
        lastCount = pb.changeCount
    }

    func update(_ id: UUID, text: String) {
        guard let i = items.firstIndex(where: { $0.id == id }),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        items[i].text = text
    }

    func remove(_ id: UUID) { items.removeAll { $0.id == id } }
    func clear() { items.removeAll() }
}

// MARK: - Mitteilungs-Badges im Dock (WhatsApp, Discord, Mail …)

final class DockBadgeMonitor: ObservableObject {
    struct Badge: Identifiable, Equatable {
        var id: String { bundleID }
        let bundleID: String
        let name: String
        let label: String
    }

    static let shared = DockBadgeMonitor()
    @Published private(set) var badges: [Badge] = []
    private var last: [String: Int] = [:]
    private var first = true
    private var timer: Timer?
    private let queue = DispatchQueue(label: "notch.badges", qos: .utility)

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        if !Prefs.on(Prefs.showBadges), !badges.isEmpty { badges = [] }
        guard Prefs.on(Prefs.showBadges), AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return }
        let pid = dock.processIdentifier
        queue.async { [weak self] in
            let app = AXUIElementCreateApplication(pid)
            var result: [Badge] = []
            for list in AX.children(app) where AX.string(list, kAXRoleAttribute as String) == "AXList" {
                for item in AX.children(list) {
                    guard let label = AX.string(item, "AXStatusLabel"), !label.isEmpty else { continue }
                    var name = AX.string(item, kAXTitleAttribute as String) ?? ""
                    var bundle = name
                    if let u = AX.attr(item, "AXURL") as? URL, let b = Bundle(url: u)?.bundleIdentifier { bundle = b }
                    if name.isEmpty || AppInfo.looksLikeBundleID(name) { name = AppInfo.humanize(bundle) }
                    // Badge-Text säubern (unsichtbare Steuerzeichen entfernen)
                    let clean = label.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format }
                    result.append(Badge(bundleID: bundle, name: name, label: String(String.UnicodeScalarView(clean))))
                }
            }
            DispatchQueue.main.async { self?.apply(result) }
        }
    }

    private func apply(_ result: [Badge]) {
        if result != badges { badges = result }
        var counts: [String: Int] = [:]
        for b in result { counts[b.bundleID] = Int(b.label) ?? 1 }
        defer { last = counts; first = false }
        guard !first else { return }
        for b in result {
            let now = counts[b.bundleID] ?? 0
            let before = last[b.bundleID] ?? 0
            guard now > before, !AppInfo.isVisiblyFrontmost(b.bundleID) else { continue }
            // Kann Notch Island Mitteilungen direkt lesen, ist der Zähler überflüssig („7 neue Mitteilungen“ doppelt)
            if NotificationDBMonitor.shared.available && Prefs.on(Prefs.showBanners) { continue }
            if !Opt.notificationsAllowed(b.bundleID) { continue }
            let diff = now - before
            // Kurz warten: kommt in der Zeit die eigentliche Mitteilung (Banner), entfällt der Zähler-Hinweis
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if NotificationBannerMonitor.shared.shownRecently(b.bundleID, within: 25) { return }
                IslandModel.shared.show(Toast(image: AppInfo.icon(b.bundleID), tint: .red, title: b.name,
                                              subtitle: diff == 1 ? tr("Neue Mitteilung") : "\(diff) neue Mitteilungen",
                                              trailing: .text(b.label), duration: 4,
                                              onTap: { AppInfo.activate(b.bundleID) }))
            }
        }
    }
}
