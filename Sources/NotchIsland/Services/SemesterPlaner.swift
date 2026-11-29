import AppKit
import SwiftUI

/// Optionale Anbindung an den Semester-Planer (eigenständige Mac-App für Studium und Termine).
///
/// Ist der Semester-Planer installiert, kann „Als Nächstes“ seine Termine, Vorlesungen, Prüfungen und Fristen
/// statt der Apple-Kalender zeigen. Gelesen wird nur seine Datendatei in
/// ~/Library/Application Support/SemesterPlaner – dafür braucht es keine Freigabe.
/// Ohne Semester-Planer ändert sich nichts: die Option taucht gar nicht erst auf.
enum SemesterPlaner {
    static var dataDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SemesterPlaner", isDirectory: true)
    }
    static var dataFile: URL { dataDir.appendingPathComponent("data.json") }
    static var externalFile: URL { dataDir.appendingPathComponent("external.json") }

    /// Semester-Planer vorhanden (Daten oder App)?
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: dataFile.path) || appURL != nil
    }

    /// Die App selbst – ihre Bundle-ID hängt vom Besitzer ab (…​.semesterplaner), darum über Name/Endung suchen
    static var appURL: URL? {
        if let r = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier?.hasSuffix(".semesterplaner") == true }),
           let u = r.bundleURL { return u }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in ["/Applications", home + "/Applications"] {
            for name in ["Semester-Planer.app", "SemesterPlaner.app"] {
                let u = URL(fileURLWithPath: dir).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: u.path) { return u }
            }
        }
        return nil
    }

    static func open() {
        if let u = appURL { NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration()) }
    }

    // MARK: Datenformat (nur die Felder, die die Insel braucht)

    private struct Data_: Decodable {
        var courses: [Course]?
        var items: [Item]?
    }
    private struct Course: Decodable {
        var id: String
        var name: String
        var short: String?
        var colorHex: String?
        var archived: Bool?
    }
    private struct Item: Decodable {
        var id: String
        var title: String
        var kind: String
        var area: String?
        var courseID: String?
        var due: Date
        var end: Date?
        var allDay: Bool?
        var status: String?
        var location: String?
        var links: [String]?
        var notes: String?
        var tentative: Bool?
        var spanEnd: Date?
    }
    private struct External: Decodable {
        struct Event: Decodable {
            var id: String
            var title: String
            var start: Date
            var end: Date
            var allDay: Bool
            var calendarTitle: String?
            var colorHex: String?
            var location: String?
        }
        var events: [Event]?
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

    private static func areaHex(_ a: String?) -> String {
        switch a {
        case "privat": return "#2BB673"
        case "job": return "#C0841A"
        case "bewerbung": return "#9B59B6"
        default: return "#4F7CFF"
        }
    }

    // MARK: Auswertung

    struct Result {
        var events: [CalendarService.AgendaEvent] = []
        var agenda: [CalendarService.AgendaEvent] = []
        var tasks: [CalendarService.AgendaTask] = []
        var ok = false
    }

    /// Agenda der nächsten 7 Tage (auch ganztägig), daraus die Termine der nächsten 36 Stunden (wie beim Kalender),
    /// und offene Fristen/Todos der nächsten 7 Tage
    static func load(now: Date = Date()) -> Result {
        guard let raw = try? Data(contentsOf: dataFile), let data = try? decoder().decode(Data_.self, from: raw) else { return Result() }
        var res = Result(ok: true)
        let courses = Dictionary((data.courses ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let week = now.addingTimeInterval(7 * 86400)
        let today = Calendar.current.startOfDay(for: now)

        for it in data.items ?? [] where it.status != "done" && it.tentative != true {
            let c = it.courseID.flatMap { courses[$0] }
            let hex = it.kind == "birthday" ? "#E84393" : (c?.colorHex ?? areaHex(it.area))
            let tag = (c?.short?.isEmpty == false ? c?.short : nil) ?? c?.name
            switch it.kind {
            case "exam", "event", "lecture", "birthday":
                guard it.spanEnd == nil else { continue }
                let allDay = it.allDay == true || it.kind == "birthday"
                let end = it.end ?? it.due.addingTimeInterval(allDay ? 86400 : 3600)
                guard (allDay ? end > today : end > now), it.due < week else { continue }
                let texts = [it.location, it.notes] + (it.links ?? []).map { Optional($0) }
                res.agenda.append(.init(id: "sp:" + it.id, title: it.title, start: it.due, end: end,
                                        color: NSColor(hex: hex) ?? .systemBlue,
                                        location: (it.location?.isEmpty == false) ? it.location : nil,
                                        joinURL: CalendarService.findJoinURL(in: texts.compactMap { $0 }),
                                        tag: tag,
                                        symbol: ["exam": "graduationcap.fill", "lecture": "book", "birthday": "gift"][it.kind],
                                        allDay: allDay))
            case "deadline", "todo":
                // die nächsten 7 Tage; Überfälliges nur, wenn es höchstens 2 Tage her ist (alte Reste nicht ewig zeigen)
                guard it.due < week, it.due > now.addingTimeInterval(-2 * 86400) else { continue }
                res.tasks.append(.init(id: "sp:" + it.id, title: it.title, due: it.due,
                                       allDay: it.allDay ?? (it.kind == "deadline"),
                                       color: NSColor(hex: hex) ?? .systemBlue,
                                       symbol: it.kind == "deadline" ? "flag.fill" : "checklist",
                                       tag: tag ?? (it.area.map { $0 == "uni" ? "Uni" : $0.capitalized })))
            default:
                continue
            }
        }

        // Termine aus den Kalendern, die der Semester-Planer mit anzeigt
        if let rawExt = try? Data(contentsOf: externalFile), let ext = try? decoder().decode(External.self, from: rawExt) {
            let known = Set(res.agenda.map { $0.title.lowercased() + "|\(Int($0.start.timeIntervalSince1970 / 60))" })
            for e in ext.events ?? [] where (e.allDay ? e.end > today : e.end > now) && e.start < week {
                let key = e.title.lowercased() + "|\(Int(e.start.timeIntervalSince1970 / 60))"
                guard !known.contains(key) else { continue }
                res.agenda.append(.init(id: "spx:" + e.id, title: e.title, start: e.start, end: e.end,
                                        color: e.colorHex.flatMap { NSColor(hex: $0) } ?? .systemRed,
                                        location: (e.location?.isEmpty == false) ? e.location : nil,
                                        joinURL: CalendarService.findJoinURL(in: [e.location].compactMap { $0 }),
                                        tag: e.calendarTitle, symbol: nil, allDay: e.allDay))
            }
        }
        res.agenda.sort { ($0.start, $0.allDay ? 0 : 1) < ($1.start, $1.allDay ? 0 : 1) }
        let horizon = now.addingTimeInterval(36 * 3600)
        res.events = res.agenda.filter { !$0.allDay && $0.start < horizon }
        res.tasks.sort { $0.due < $1.due }
        return res
    }
}

extension NSColor {
    convenience init?(hex: String) {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = UInt64(h, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}
