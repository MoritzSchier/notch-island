import AppKit
import SwiftUI

/// Nutzungslimits für Antigravity / Gemini und Claude-Modelle in Antigravity (jeweils 5-Stunden- & Wochen-Fenster).
/// Nutzt die offizielle Antigravity CLI (`agy usage --json`) oder eine optionale lokale Datei (`~/.gemini/notch/usage.json`).
final class GeminiUsage: ObservableObject {
    static let shared = GeminiUsage()
    static let installCommand = "curl -fsSL https://antigravity.google/cli/install.sh | bash"

    enum ModelGroup: String, CaseIterable, Equatable {
        case gemini
        case claude

        var title: String {
            switch self {
            case .gemini: return "Antigravity · Gemini"
            case .claude: return tr("Claude in Antigravity")
            }
        }
    }

    enum WindowKind: String, CaseIterable, Equatable {
        case fiveHour
        case weekly

        var label: String {
            switch self {
            case .fiveHour: return tr("5 Std")
            case .weekly: return tr("Woche")
            }
        }
    }

    struct Window: Identifiable, Equatable {
        let id: String
        let group: ModelGroup
        let kind: WindowKind
        let utilization: Double      // 0…100 (% genutzt)
        let remainingPercent: Double // 0…100 (% verbleibend)
        let resetsAt: Date?

        var label: String { kind.label }
    }

    enum State: Equatable {
        case unknown, loading, cliMissing, loggedOut, ok, error(String)
    }

    @Published private(set) var windows: [Window] = []
    @Published private(set) var state: State = .unknown
    @Published private(set) var updatedAt: Date?

    private var timer: Timer?
    private var inFlight = false
    private var lastFetchAttempt: Date = .distantPast

    /// Optionale lokale Usage-Datei (z. B. vom Benutzer oder Hook abgelegtes `agy usage --json`).
    static var localFile: URL {
        if let override = ProcessInfo.processInfo.environment["NOTCH_GEMINI_USAGE_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/notch/usage.json")
    }

    /// Erwartete zusätzliche Höhe im Gemini-Tab, damit die Insel exakt passt.
    var stripHeight: CGFloat {
        if state == .ok && !windows.isEmpty { return 94 }
        return 52
    }

    func windows(for group: ModelGroup) -> [Window] {
        windows.filter { $0.group == group }
    }

    func start() {
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
                self?.refresh(force: true)
            }
        }
        refresh(force: true)
    }

    func refreshIfNeeded() {
        if Date().timeIntervalSince(lastFetchAttempt) >= 30 || state == .unknown {
            refresh(force: false)
        }
    }

    func refresh(force: Bool = true) {
        if applyLocal() && !force { return }
        guard !inFlight else { return }
        if !force, Date().timeIntervalSince(lastFetchAttempt) < 20, state == .ok { return }

        lastFetchAttempt = Date()
        guard let agyPath = Self.resolveCLIPath() else {
            if applyLocal() { return }
            state = .cliMissing
            return
        }

        inFlight = true
        if windows.isEmpty { state = .loading }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = Self.fetchViaCLI(executablePath: agyPath)
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                switch outcome {
                case .success(let list):
                    if list != self.windows { self.windows = list }
                    self.state = .ok
                    self.updatedAt = Date()
                case .loggedOut:
                    if !self.applyLocal() {
                        self.state = .loggedOut
                    }
                case .error(let msg):
                    if !self.applyLocal() {
                        self.state = .error(msg)
                    }
                }
            }
        }
    }

    func copyInstallCommand() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Self.installCommand, forType: .string)
        IslandModel.shared.show(Toast(
            symbol: "terminal.fill",
            tint: .gemini,
            title: tr("Installationsbefehl kopiert"),
            subtitle: tr("Im Terminal einfügen & danach „agy“ anmelden"),
            duration: 3.5
        ))
    }

    func openTerminalForLogin() {
        let cmd = Self.resolveCLIPath() ?? "agy"
        let escaped = cmd.replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
    }

    @discardableResult
    private func applyLocal() -> Bool {
        guard FileManager.default.fileExists(atPath: Self.localFile.path),
              let vals = try? Self.localFile.resourceValues(forKeys: [.contentModificationDateKey]),
              let mod = vals.contentModificationDate,
              Date().timeIntervalSince(mod) < 600,
              let data = try? Data(contentsOf: Self.localFile),
              let list = Self.parse(data: data), !list.isEmpty else { return false }
        if list != windows { windows = list }
        if state != .ok { state = .ok }
        updatedAt = mod
        return true
    }

    // MARK: - CLI-Ausführung

    private enum FetchOutcome {
        case success([Window])
        case loggedOut
        case error(String)
    }

    static func resolveCLIPath() -> String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if let custom = env["NOTCH_AGY_PATH"], !custom.isEmpty, fm.isExecutableFile(atPath: custom) {
            return custom
        }
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            home + "/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            home + "/.antigravity/bin/agy",
            home + "/.gemini/antigravity/bin/agy",
            "/usr/bin/agy",
        ]
        for p in candidates where fm.isExecutableFile(atPath: p) {
            return p
        }
        if let pathEnv = env["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir) + "/agy"
                if fm.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    private static func fetchViaCLI(executablePath: String) -> FetchOutcome {
        let primary = runCLI(executablePath: executablePath, arguments: ["usage", "--json"])
        if let out = parse(data: primary.stdout), !out.isEmpty {
            return .success(out)
        }
        let combined = (String(data: primary.stderr, encoding: .utf8) ?? "") + "\n" + (String(data: primary.stdout, encoding: .utf8) ?? "")
        let lower = combined.lowercased()
        if lower.contains("not logged in") || lower.contains("unauthenticated") || lower.contains("unauthorized") || lower.contains("sign in") || lower.contains("login") {
            return .loggedOut
        }
        // Fallback für ältere CLI-Builds
        let legacy = runCLI(executablePath: executablePath, arguments: ["-p", "/usage", "--output-format", "json"])
        if let out = parse(data: legacy.stdout), !out.isEmpty {
            return .success(out)
        }
        if primary.timedOut {
            return .error(tr("Zeitüberschreitung"))
        }
        let errText = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        if !errText.isEmpty {
            return .error(String(errText.prefix(60)))
        }
        return .error(tr("Keine Limit-Daten"))
    }

    private static func runCLI(executablePath: String, arguments: [String]) -> (stdout: Data, stderr: Data, status: Int32, timedOut: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executablePath)
        p.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        var timedOut = false
        let timeoutWork = DispatchWorkItem {
            if p.isRunning {
                timedOut = true
                p.terminate()
            }
        }
        do {
            try p.run()
        } catch {
            return (Data(), Data(), -1, false)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8.0, execute: timeoutWork)
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timeoutWork.cancel()
        return (out, err, p.terminationStatus, timedOut)
    }

    // MARK: - Testbarer JSON-Parser

    static func parse(data: Data, now: Date = Date()) -> [Window]? {
        // 1) Direkt als JSON-Objekt versuchen
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let windows = parseObject(obj), !windows.isEmpty {
            return windows
        }
        // 2) NDJSON (`agy usage --output-format stream-json`): jede Zeile prüfen
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            guard let lineData = String(line).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let windows = parseObject(obj), !windows.isEmpty else { continue }
            return windows
        }
        return nil
    }

    private static func parseObject(_ obj: [String: Any]) -> [Window]? {
        // Offizielles Schema: command.data.groups[].buckets[] (oder direkt data.groups / groups)
        let groups: [[String: Any]]? =
            ((obj["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
            ?? (obj["data"] as? [String: Any])?["groups"] as? [[String: Any]]
            ?? obj["groups"] as? [[String: Any]]

        if let groups {
            var collected: [Window] = []
            for g in groups {
                let gName = (g["name"] as? String ?? "").lowercased()
                let buckets = g["buckets"] as? [[String: Any]] ?? []
                for b in buckets {
                    if let w = parseBucket(b, groupName: gName) {
                        collected.append(w)
                    }
                }
            }
            if !collected.isEmpty {
                return sortAndDeduplicate(collected)
            }
        }

        // Flaches lokales Schema (Fallback für manuelle / Hook-basierte usage.json)
        let flatSpecs: [(keys: [String], group: ModelGroup, kind: WindowKind, defaultId: String)] = [
            (["gemini_5h", "gemini-5h"], .gemini, .fiveHour, "gemini-5h"),
            (["gemini_weekly", "gemini-weekly"], .gemini, .weekly, "gemini-weekly"),
            (["claude_5h", "3p_5h", "3p-5h", "claude-5h"], .claude, .fiveHour, "3p-5h"),
            (["claude_weekly", "3p_weekly", "3p-weekly", "claude-weekly"], .claude, .weekly, "3p-weekly"),
        ]
        var flat: [Window] = []
        for spec in flatSpecs {
            for k in spec.keys {
                if let entry = obj[k] as? [String: Any],
                   let (util, rem) = extractPercent(entry) {
                    let reset = parseResetDate(entry["reset_time"] ?? entry["resets_at"])
                    flat.append(Window(id: spec.defaultId, group: spec.group, kind: spec.kind,
                                       utilization: util, remainingPercent: rem, resetsAt: reset))
                    break
                }
            }
        }
        return flat.isEmpty ? nil : sortAndDeduplicate(flat)
    }

    private static func parseBucket(_ b: [String: Any], groupName: String) -> Window? {
        let id = (b["id"] as? String ?? b["bucketId"] as? String ?? "").lowercased()
        let windowRaw = (b["window"] as? String ?? "").lowercased()
        let nameRaw = (b["name"] as? String ?? "").lowercased()

        let group: ModelGroup
        if id.hasPrefix("3p") || id.contains("claude") || groupName.contains("claude") || groupName.contains("3p") || groupName.contains("gpt") {
            group = .claude
        } else if id.hasPrefix("gemini") || id.hasPrefix("agy") || groupName.contains("gemini") || groupName.contains("antigravity") {
            group = .gemini
        } else {
            return nil
        }

        let kind: WindowKind
        if windowRaw == "5h" || windowRaw == "five_hour" || id.contains("5h") || nameRaw.contains("five") || nameRaw.contains("5h") || nameRaw.contains("5-hour") {
            kind = .fiveHour
        } else if windowRaw == "weekly" || windowRaw == "week" || windowRaw == "seven_day" || id.contains("week") || id.contains("7d") || nameRaw.contains("week") {
            kind = .weekly
        } else {
            return nil
        }

        guard let (util, rem) = extractPercent(b) else { return nil }
        let reset = parseResetDate(b["reset_time"] ?? b["resets_at"])
        let wid = id.isEmpty ? "\(group.rawValue)-\(kind.rawValue)" : id
        return Window(id: wid, group: group, kind: kind, utilization: util, remainingPercent: rem, resetsAt: reset)
    }

    private static func extractPercent(_ dict: [String: Any]) -> (utilization: Double, remainingPercent: Double)? {
        if let remFrac = (dict["remaining_fraction"] as? NSNumber)?.doubleValue {
            let rem = min(100, max(0, remFrac * 100))
            let util = min(100, max(0, 100 - rem))
            return (util, rem)
        }
        if let usedPct = (dict["used_percentage"] as? NSNumber)?.doubleValue ?? (dict["utilization"] as? NSNumber)?.doubleValue {
            let util = min(100, max(0, usedPct))
            return (util, 100 - util)
        }
        return nil
    }

    private static func parseResetDate(_ raw: Any?) -> Date? {
        if let num = raw as? NSNumber {
            let d = Date(timeIntervalSince1970: num.doubleValue)
            return d.timeIntervalSince1970 > 31_536_000 ? d : nil
        }
        guard let str = raw as? String, !str.isEmpty else { return nil }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        guard let date = frac.date(from: str) ?? plain.date(from: str) else { return nil }
        // "1970-01-01T00:00:00Z" (unbenutzter 100%-Bucket) als kein aktives Reset behandeln
        return date.timeIntervalSince1970 > 31_536_000 ? date : nil
    }

    private static func sortAndDeduplicate(_ list: [Window]) -> [Window] {
        var best: [String: Window] = [:]
        for w in list {
            let key = "\(w.group.rawValue)-\(w.kind.rawValue)"
            if best[key] == nil { best[key] = w }
        }
        let order: [(ModelGroup, WindowKind)] = [
            (.gemini, .fiveHour),
            (.gemini, .weekly),
            (.claude, .fiveHour),
            (.claude, .weekly),
        ]
        return order.compactMap { g, k in best["\(g.rawValue)-\(k.rawValue)"] }
    }

    static func barColor(for group: ModelGroup, utilization: Double) -> Color {
        if utilization >= 90 { return .red }
        if utilization >= 70 { return .orange }
        return group == .gemini ? .gemini : .claude
    }
}

// MARK: - Ansicht im Gemini-/Antigravity-Tab

struct GeminiUsageStrip: View {
    @ObservedObject var usage = GeminiUsage.shared

    var body: some View {
        Group {
            switch usage.state {
            case .ok where !usage.windows.isEmpty:
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    HStack(alignment: .center, spacing: 12) {
                        groupColumn(.gemini, now: ctx.date)
                        Rectangle()
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 1, height: 52)
                        groupColumn(.claude, now: ctx.date)
                        Button { usage.refresh(force: true) } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.dim)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.white.opacity(0.06)))
                        }
                        .buttonStyle(PressableStyle())
                        .help(tr("Limits aktualisieren"))
                    }
                }
            case .cliMissing:
                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.gemini)
                    Text(tr("Antigravity-Limits (5 Std & Woche)"))
                        .font(.system(size: 11, weight: .semibold))
                    Text(tr("agy CLI erforderlich"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.dim)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    PillButton(title: tr("Befehl kopieren"), tint: Color.gemini.opacity(0.85), fg: .black) {
                        usage.copyInstallCommand()
                    }
                    PillButton(title: tr("Erneut")) { usage.refresh(force: true) }
                }
            case .loggedOut:
                HStack(spacing: 10) {
                    Image(systemName: "person.badge.key.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.gemini)
                    Text(tr("Antigravity-Limits"))
                        .font(.system(size: 11, weight: .semibold))
                    Text(tr("einmal bei der agy CLI anmelden"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.dim)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    PillButton(title: tr("Terminal öffnen"), tint: Color.gemini.opacity(0.85), fg: .black) {
                        usage.openTerminalForLogin()
                    }
                    PillButton(title: tr("Erneut")) { usage.refresh(force: true) }
                }
            case .loading, .unknown:
                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.gemini)
                    Text(tr("Antigravity-Limits werden geladen …"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.dim)
                    Spacer(minLength: 0)
                }
            case .error(let e):
                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.gemini)
                    Text(tr("Antigravity-Limits nicht verfügbar (\(e))"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.dim)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    PillButton(title: tr("Erneut")) { usage.refresh(force: true) }
                }
            case .ok:
                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.gemini)
                    Text(tr("Keine Limit-Daten"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.dim)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.cardFill))
        .onAppear { GeminiUsage.shared.refreshIfNeeded() }
    }

    private func groupColumn(_ group: GeminiUsage.ModelGroup, now: Date) -> some View {
        let items = usage.windows(for: group)
        let accent: Color = group == .gemini ? .gemini : .claude
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(group.title)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .lineLimit(1)
            }
            if items.isEmpty {
                Text(tr("Keine Daten"))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.dim)
            } else {
                HStack(spacing: 12) {
                    ForEach(items) { w in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(w.label)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.dim)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text("\(Int(w.utilization.rounded())) %")
                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                    .foregroundStyle(GeminiUsage.barColor(for: group, utilization: w.utilization))
                            }
                            ProgressBar(
                                progress: w.utilization / 100,
                                color: GeminiUsage.barColor(for: group, utilization: w.utilization),
                                height: 4
                            )
                            Text(w.resetsAt.map { ClaudeUsage.resetText($0, now: now) } ?? tr("bereit"))
                                .font(.system(size: 8.5))
                                .foregroundStyle(Color.white.opacity(0.4))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
