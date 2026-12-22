import AppKit
import SwiftUI
import ApplicationServices

/// Eine Erlaubnis-Anfrage aus der Claude-App ("Einmal erlauben", "Immer erlauben", "Ablehnen" …),
/// gespiegelt in die Notch. Die Knöpfe drücken über die Bedienungshilfen exakt die Knöpfe in Claude.
struct PermissionPrompt: Equatable {
    enum Kind { case permission, question }
    struct Option: Identifiable, Equatable {
        enum Role { case allow, always, deny, other }
        let id: Int
        let label: String
        let role: Role
        var detail: String = ""
        var checked = false
    }
    var provider: AIProvider = .claude
    var kind: Kind = .permission
    let key: String
    let title: String
    let detail: String
    var options: [Option]
    /// Bei Rückfragen: Seite x von y (mehrere Fragen nacheinander)
    var progress: String = ""
    /// Mehrfachauswahl: Optionen umschalten, dann „Weiter/Absenden“
    var multi = false
    /// Session, aus der die Anfrage kommt (für Ampel und Klick)
    var sessionId: String? = nil
    /// Name der Session für die Kopfzeile
    var source = ""
    /// Eigene Antwort per Textfeld möglich
    var allowsText = false
    /// Platzhalter: Es wartet etwas, der Inhalt ist aber noch nicht lesbar (siehe `WaitingRequest`)
    var waiting = false
}

enum PermissionScanner {
    struct Found {
        var prompt: PermissionPrompt
        let elements: [AXUIElement]
        /// Fenster, in dem die Anfrage steht (für „Zum Chat“)
        var window: AXUIElement? = nil
        var bundleID: String = Const.claudeBundle
    }

    static func role(for label: String) -> PermissionPrompt.Option.Role? {
        let l = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !l.isEmpty, l.count <= 40 else { return nil }
        let deny = ["nicht erlauben", "nicht zulassen", "ablehnen", "verweigern", "abweisen", "deny", "decline",
                    "don't allow", "dont allow", "do not allow", "reject", "disallow"]
        let always = ["immer erlauben", "immer zulassen", "always allow", "allow always", "für diesen chat", "for this chat",
                      "für diese unterhaltung", "for this conversation", "für diese sitzung", "for this session", "allow for", "dauerhaft"]
        let allow = ["einmal erlauben", "allow once", "erlauben", "zulassen", "allow", "genehmigen", "approve", "bestätigen"]
        if deny.contains(where: { l.contains($0) }) { return .deny }
        if always.contains(where: { l.contains($0) }) { return .always }
        if allow.contains(where: { l.contains($0) }) { return .allow }
        return nil
    }

    static func label(of el: AXUIElement) -> String {
        [AX.string(el, kAXTitleAttribute as String), AX.string(el, kAXDescriptionAttribute as String)]
            .compactMap { $0 }.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
    }

    /// Alle offenen Erlaubnis-Dialoge (z. B. mehrere Agenten gleichzeitig) – jeder nur einmal.
    static func buildAll(from candidates: [AXUIElement]) -> [Found] {
        var out: [Found] = []
        var consumed: [AXUIElement] = []
        for seed in candidates where role(for: label(of: seed)) != .deny {
            if consumed.contains(where: { CFEqual($0, seed) }) { continue }
            consumed.append(seed)
            guard let f = build(from: [seed]) else { continue }
            consumed.append(contentsOf: f.elements)
            let duplicate = out.contains { o in
                o.prompt.key == f.prompt.key && f.elements.allSatisfy { e in o.elements.contains { x in CFEqual(x, e) } }
            }
            if !duplicate {
                out.append(f)
            }
            if out.count >= 6 { break }
        }
        return out
    }

    /// Der Satz über den Knöpfen kommt oft in Stücken an („Claude möchte“ · „Bash“ · „verwenden“) – wieder zusammensetzen.
    static func headline(_ texts: [String], dialogName: String?) -> (title: String, rest: [String]) {
        if let d = dialogName { return (String(d.prefix(140)), texts.filter { !d.contains($0) }) }
        guard var title = texts.first else { return (tr("Claude braucht deine Erlaubnis"), []) }
        var used = 1
        while used < min(texts.count, 5), title.count < 45, !(title.last.map { ".?!…".contains($0) } ?? false) {
            title += " " + texts[used]
            used += 1
        }
        return (String(title.prefix(140)), Array(texts.dropFirst(used)))
    }

    /// Beschriftung des Dialogs selbst, falls Claude eine vergibt
    private static func dialogName(_ container: AXUIElement) -> String? {
        var el = container
        for _ in 0..<4 {
            let sub = AX.string(el, kAXSubroleAttribute as String) ?? ""
            if ["AXApplicationAlertDialog", "AXApplicationDialog", "AXApplicationGroup"].contains(sub) {
                let l = label(of: el).trimmingCharacters(in: .whitespacesAndNewlines)
                if l.count > 10 { return l }
            }
            guard let p = AX.attr(el, kAXParentAttribute as String), CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
            el = p as! AXUIElement   // Typ oben geprüft
        }
        return nil
    }

    /// Aus gefundenen Erlauben/Ablehnen-Knöpfen den gemeinsamen Dialog-Bereich bestimmen.
    static func build(from candidates: [AXUIElement]) -> Found? {
        guard let seed = candidates.first(where: { role(for: label(of: $0)) != .deny }) else { return nil }
        var container = seed
        for _ in 0..<7 {
            guard let p = AX.attr(container, kAXParentAttribute as String),
                  CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            container = p as! AXUIElement   // Typ oben geprüft
            var buttons: [(AXUIElement, String, PermissionPrompt.Option.Role)] = []
            var texts: [String] = []
            var stack = [container]
            var visited = 0
            while let el = stack.popLast(), visited < 500 {
                visited += 1
                let r = AX.string(el, kAXRoleAttribute as String) ?? ""
                if r == (kAXButtonRole as String) {
                    if let enabled = AX.attr(el, kAXEnabledAttribute as String) as? Bool, !enabled { continue }
                    let l = label(of: el)
                    if let role = role(for: l) { buttons.append((el, l, role)) }
                    continue
                }
                if r == (kAXStaticTextRole as String), let v = AX.string(el, kAXValueAttribute as String) {
                    let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.count > 2 && !t.hasSuffix(":") && !texts.contains(t) { texts.append(t) }
                }
                stack.append(contentsOf: AX.children(el).reversed())
            }
            let hasAllow = buttons.contains { $0.2 == .allow || $0.2 == .always }
            let hasDeny = buttons.contains { $0.2 == .deny }
            if hasAllow && hasDeny {
                // gleiche Beschriftungen nur einmal
                var seen = Set<String>()
                let unique = buttons.filter { seen.insert($0.1.lowercased()).inserted }.prefix(4)
                let options = unique.enumerated().map { PermissionPrompt.Option(id: $0.offset, label: $0.element.1, role: $0.element.2) }
                let labels = Set(unique.map { $0.1 })
                let info = texts.filter { !labels.contains($0) }
                let (title, rest) = headline(info, dialogName: dialogName(container))
                let detail = rest.prefix(3).joined(separator: " · ")
                let key = options.map(\.label).joined(separator: "|") + "|" + String(title.prefix(60))
                return Found(prompt: PermissionPrompt(key: key, title: title, detail: String(detail.prefix(180)), options: options),
                             elements: unique.map { $0.0 })
            }
        }
        return nil
    }
}

/// Rückfragen von Claude („Claude hat dir 3 Fragen gestellt“ – Karte über dem Eingabefeld).
/// Erkannt an der Karte mit der CSS-Klasse „--cds-question-row-h“ (sprachunabhängig).
enum QuestionScanner {
    static func isCard(_ el: AXUIElement) -> Bool {
        guard AX.string(el, kAXSubroleAttribute as String) == "AXApplicationGroup" else { return false }
        let dom = (AX.attr(el, "AXDOMClassList") as? [String])?.joined(separator: " ") ?? ""
        return dom.contains("cds-question-row-h")
    }

    private static let navWords = ["vorherige", "nächste", "minimieren", "previous", "next question", "minimize", "collapse", "einklappen"]
    private static let skipWords = ["überspringen", "skip"]

    static func parse(_ card: AXUIElement) -> PermissionScanner.Found? {
        var texts: [String] = []
        var optionEls: [(AXUIElement, String, Bool)] = []
        var skip: (AXUIElement, String)?
        var extras: [(AXUIElement, String)] = []
        var progress = ""
        var stack = [card]
        var visited = 0
        while let el = stack.popLast(), visited < 400 {
            visited += 1
            let role = AX.string(el, kAXRoleAttribute as String) ?? ""
            if role == (kAXCheckBoxRole as String) || role == (kAXRadioButtonRole as String) {
                let l = PermissionScanner.label(of: el).trimmingCharacters(in: .whitespacesAndNewlines)
                if !l.isEmpty {
                    let on = (AX.attr(el, kAXValueAttribute as String) as? NSNumber)?.intValue == 1
                    optionEls.append((el, l, on))
                }
                continue
            }
            if role == (kAXButtonRole as String) {
                let l = PermissionScanner.label(of: el).trimmingCharacters(in: .whitespacesAndNewlines)
                let low = l.lowercased()
                if low.isEmpty || navWords.contains(where: { low.contains($0) }) { continue }
                if skipWords.contains(where: { low.contains($0) }) { skip = (el, l) } else { extras.append((el, l)) }
                continue
            }
            if role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) { continue }
            if role == (kAXStaticTextRole as String),
               let v = AX.string(el, kAXValueAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                if v.range(of: #"^\d+\s+(von|of)\s+\d+$"#, options: .regularExpression) != nil { progress = v }
                else if !texts.contains(v) { texts.append(v) }
            }
            stack.append(contentsOf: AX.children(el).reversed())
        }
        guard !optionEls.isEmpty else { return nil }
        var question = texts.first ?? ""
        if question.isEmpty, let d = AX.string(card, kAXDescriptionAttribute as String) {
            question = d.components(separatedBy: ". ").first ?? d
        }
        var options: [PermissionPrompt.Option] = []
        var elements: [AXUIElement] = []
        for (i, o) in optionEls.prefix(6).enumerated() {
            let (label, detail) = split(o.1)
            options.append(.init(id: i, label: label, role: .other, detail: detail, checked: o.2))
            elements.append(o.0)
        }
        let multi = !extras.isEmpty
        for e in extras.prefix(1) {
            options.append(.init(id: options.count, label: e.1, role: .allow))
            elements.append(e.0)
        }
        if let s = skip {
            options.append(.init(id: options.count, label: s.1, role: .deny))
            elements.append(s.0)
        }
        let key = "q|" + question + "|" + optionEls.map(\.1).joined(separator: "|")
        let prompt = PermissionPrompt(kind: .question, key: key, title: String(question.prefix(140)),
                                      detail: multi ? tr("Mehrere Antworten möglich") : "",
                                      options: options, progress: progress, multi: multi)
        return PermissionScanner.Found(prompt: prompt, elements: elements)
    }

    /// Beschriftung + Beschreibung stehen in Claude in einem Text („Gründlich Alles testen …“).
    /// Trennen, wo es eindeutig geht: nach „(Recommended)“/„(Empfohlen)“ oder einem Doppelpunkt/Gedankenstrich.
    static func split(_ s: String) -> (String, String) {
        for marker in ["(Recommended)", "(Empfohlen)", " – ", " - ", ": "] {
            if let r = s.range(of: marker) {
                let head = s[..<(marker.hasPrefix("(") ? r.upperBound : r.lowerBound)].trimmingCharacters(in: .whitespaces)
                let tail = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !head.isEmpty && head.count <= 60 { return (head, tail) }
            }
        }
        return (s, "")
    }
}

extension ClaudeService {
    /// Antwort aus der Notch → passenden Knopf in Claude drücken.
    func respond(_ option: PermissionPrompt.Option) {
        guard let p = permission else { return }
        if p.waiting {
            respondWaiting(p, option)
            return
        }
        if p.key.hasPrefix("ext|") {
            respondCode(p, option)
            return
        }
        // Mehrfachauswahl: nur umschalten, Karte bleibt offen
        if p.kind == .question, p.multi, option.role == .other {
            if option.id < permissionElements.count {
                _ = AXUIElementPerformAction(permissionElements[option.id], kAXPressAction as CFString)
                var np = p
                if let i = np.options.firstIndex(where: { $0.id == option.id }) { np.options[i].checked.toggle() }
                permission = np
                haptic()
            }
            return
        }
        lastPromptAt = Date()
        answeredKey = p.key
        answeredAt = Date()
        answeredLabel = option.label
        waiting.answered(title: p.source)
        retried = false
        permission = nil
        DevBridge.log("Antwort: \(option.label)")
        let isQuestion = p.kind == .question
        let provider = p.provider
        let demo = permissionIsDemo
        if option.id >= 0, option.id < permissionElements.count {
            let el = permissionElements[option.id]
            let targetBundle = attentionBundleID
            if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
                notifySent(option, isQuestion: isQuestion, provider: provider)
            } else {
                // AXPress abgelehnt → echter Mausklick; Bestätigung erst, wenn er wirklich ausgeführt wurde
                retried = true
                AXClicker.click(el, window: attentionWindow, bundleID: targetBundle) { [weak self] clicked in
                    if clicked { self?.notifySent(option, isQuestion: isQuestion, provider: provider) } else { self?.notDelivered(option) }
                }
            }
        } else if !demo {
            notDelivered(option)
        }
        permissionElements = []
        haptic()
        permissionIsDemo = false
        IslandModel.shared.setNeedsRecompute()
    }

    private func notifySent(_ option: PermissionPrompt.Option, isQuestion: Bool, provider: AIProvider = .claude) {
        let sub = provider == .gemini ? tr("an Gemini gesendet") : tr("an Claude gesendet")
        if isQuestion {
            // Nächste Frage wird gleich automatisch erkannt – nur kurze Bestätigung
            guard option.role != .deny else { return }
            IslandModel.shared.show(Toast(symbol: "checkmark.bubble.fill", tint: .green, title: option.label,
                                          subtitle: sub, trailing: .check, duration: 1.4))
        } else {
            IslandModel.shared.show(Toast(
                symbol: option.role == .deny ? "hand.raised.slash.fill" : "checkmark.shield.fill",
                tint: option.role == .deny ? .red : .green,
                title: option.label, subtitle: sub, trailing: option.role == .deny ? .none : .check, duration: 1.8))
        }
    }

    /// Antwort kam nicht an → Hinweis mit Sprung zum richtigen Chat
    private func notDelivered(_ option: PermissionPrompt.Option) {
        focusChat()
        IslandModel.shared.show(Toast(symbol: "exclamationmark.triangle.fill", tint: .orange,
                                      title: tr("„\(option.label)“ hat nicht geklappt – bitte im Chat bestätigen"), duration: 3))
    }

    func openClaudeForPermission() {
        if let p = permission, p.waiting {
            openWaiting(p.key, inIsland: false)
            return
        }
        if let p = permission, p.key.hasPrefix("ext|") {
            // Hook-Anfrage: zurück ans Terminal bzw. an Antigravity
            let back = p.options.first { $0.role == .other && p.kind == .permission }
                ?? p.options.first { $0.role == .deny && p.kind == .question }
                ?? .init(id: 101, label: tr("Im Terminal"), role: .deny)
            respondCode(p, back)
            return
        }
        permission = nil
        focusChat()
    }

    func refreshPromptQueue() {
        applyPrompts(lastAXPrompts)
    }

    /// Alle offenen Anfragen (Claude Desktop, Gemini App, Claude Code, Antigravity & Gemini CLI).
    /// Gezeigt wird immer eine; nach der Antwort kommt automatisch die nächste.
    func applyPrompts(_ found: [PermissionScanner.Found]) {
        guard !permissionIsDemo else { return }
        var list = found + GeminiService.shared.lastAXPrompts
        // gerade beantwortet → kurz ignorieren, bis die App den Dialog geschlossen hat.
        // Ist er nach 1,5 s immer noch da, kam der Klick nicht an → einmal erneut drücken.
        if let i = list.firstIndex(where: { $0.prompt.key == answeredKey }), Date().timeIntervalSince(answeredAt) < 8 {
            let f = list[i]
            if !retried, Date().timeIntervalSince(answeredAt) > 1.2,
               let j = f.prompt.options.firstIndex(where: { $0.label == answeredLabel }), j < f.elements.count {
                retried = true
                DevBridge.log("Klick kam nicht an – Mausklick: \(answeredLabel)")
                AXClicker.click(f.elements[j], window: f.window, bundleID: f.bundleID)
            }
            list.remove(at: i)
        }
        let all = withWaiting(list)
        if queueCount != all.count { queueCount = all.count }
        guard !all.isEmpty else {
            if permission != nil { permission = nil }
            permissionElements = []
            return
        }
        // Die gerade gezeigte Anfrage bleibt stehen, solange es sie noch gibt
        // (außer die im Hintergrund geholte Anfrage ist da: dann genau diese)
        let fetched = fetching.flatMap { f in all.first { !$0.prompt.waiting && WaitingTracker.same($0.prompt.source, f.title) } }
        if fetched != nil { fetching = nil }
        let pick = fetched ?? all.first(where: { $0.prompt.key == permission?.key }) ?? all[0]
        permissionElements = pick.elements
        lastPromptAt = Date()
        if let w = pick.window { attentionWindow = w; attentionBundleID = pick.bundleID }
        if pick.prompt.waiting, permission?.key == pick.prompt.key {
            if permission != pick.prompt { permission = pick.prompt }
            return
        }
        if permission?.key != pick.prompt.key {
            permission = pick.prompt
            DevBridge.log("\(pick.prompt.waiting ? "Wartender Chat" : pick.prompt.kind == .question ? "Rückfrage" : "Erlaubnis") erkannt (\(all.count) offen)")   // nie den Inhalt protokollieren
            if fetched == nil { NSSound(named: "Funk")?.play() }
            haptic()
        } else if pick.prompt.multi == false, permission != pick.prompt, pick.prompt.kind == .question {
            permission = pick.prompt
        }
    }

    /// Lesbare Anfragen zuerst, dann die Hook-Anfragen, dann Chats, von denen nur bekannt ist, dass sie warten.
    private func withWaiting(_ readable: [PermissionScanner.Found]) -> [PermissionScanner.Found] {
        let known = readable + externalPrompts.map { PermissionScanner.Found(prompt: $0, elements: []) }
        return known + waitingPrompts(covered: known.map(\.prompt.source).filter { !$0.isEmpty })
    }

    // MARK: Hook-Warteschlange

    func dropExternal(_ id: String) {
        codeRequests[id] = nil
        externalPrompts.removeAll { $0.key == "ext|" + id }
        refreshPromptQueue()
    }

    /// Zwischen mehreren gleichzeitig offenen Anfragen wechseln (Klick auf „x offen“).
    func cyclePrompt() {
        let all = withWaiting(lastAXPrompts + GeminiService.shared.lastAXPrompts)
        guard all.count > 1 else { return }
        let idx = all.firstIndex(where: { $0.prompt.key == permission?.key }) ?? 0
        let next = all[(idx + 1) % all.count]
        permissionElements = next.elements
        if let w = next.window { attentionWindow = w; attentionBundleID = next.bundleID }
        permission = next.prompt
        haptic()
        IslandModel.shared.setNeedsRecompute()
    }

    func demoQuestion() {
        permissionIsDemo = true
        permissionElements = []
        permission = PermissionPrompt(kind: .question, key: "demoq", title: "Welchen Weg möchtest du gehen?",
                                      detail: tr("Claude möchte wissen, wie es weitermachen soll"),
                                      options: [.init(id: 0, label: tr("Schnell & einfach"), role: .other, detail: tr("Nur das Nötigste, in 5 Minuten fertig")),
                                                .init(id: 1, label: tr("Gründlich"), role: .other, detail: tr("Alles testen und dokumentieren")),
                                                .init(id: 2, label: tr("Erst einen Plan zeigen"), role: .other, detail: ""),
                                                .init(id: 3, label: tr("Überspringen"), role: .deny)], progress: "1 von 2")
        IslandModel.shared.setNeedsRecompute()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.permissionIsDemo else { return }
            self.permissionIsDemo = false
            self.permission = nil
        }
    }

    func demoPermission() {
        permissionIsDemo = true
        permissionElements = []
        permission = PermissionPrompt(key: "demo", title: "Claude möchte „notch_status“ von notch-island verwenden",
                                      detail: tr("Zeigt den Fortschritt einer Aufgabe in der Notch"),
                                      options: [.init(id: 0, label: tr("Ablehnen"), role: .deny),
                                                .init(id: 1, label: tr("Einmal erlauben"), role: .allow),
                                                .init(id: 2, label: tr("Immer erlauben"), role: .always)])
        IslandModel.shared.setNeedsRecompute()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.permissionIsDemo else { return }
            self.permissionIsDemo = false
            self.permission = nil
        }
    }
}

/// Privater Austauschordner mit dem Claude-Code-Hook (notch-mcp --hook permission)
enum HookChannel {
    static var dir: URL = {
        if let custom = ProcessInfo.processInfo.environment["NOTCH_HOOK_DIR"], !custom.isEmpty {
            let d = URL(fileURLWithPath: custom)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return d
        }
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/NotchIsland/hook")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d
    }()

    /// Anfrage lesen, die der Hook abgelegt hat
    /// Lebt der wartende Hook-Prozess noch? (Antwortet man im Terminal, beendet Claude Code ihn.)
    static func isAlive(_ id: String) -> Bool {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("req-\(id).json")),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        guard let pid = (d["pid"] as? NSNumber)?.int32Value, pid > 0 else { return true }
        return kill(pid, 0) == 0
    }

    /// Läuft dieser Prozess und ist er wirklich unser Helfer (Prozessnummern werden wiederverwendet)?
    static func isHelperRunning(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return String(cString: buf).hasPrefix("notch-mcp")
    }

    /// Nach einem Neustart der Insel: noch wartende Hook-Anfragen wieder aufnehmen, Reste abgestürzter Hooks löschen.
    static func restore() {
        let fm = FileManager.default
        var alive = Set<String>()
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            let name = f.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("req-"), let data = try? Data(contentsOf: f),
                  let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = (d["pid"] as? NSNumber)?.int32Value, isHelperRunning(pid) else { continue }
            let id = String(name.dropFirst(4))
            alive.insert(id)
            ClaudeService.shared.addCodeRequest(id: id, kind: d["kind"] as? String == "question" || d["questions"] != nil ? .question : .permission)
        }
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(m) > 900, !alive.contains(where: { f.lastPathComponent.contains($0) }) { try? fm.removeItem(at: f) }
        }
    }
}

// MARK: - Ansicht in der Notch

struct PermissionView: View {
    @ObservedObject var claude = ClaudeService.shared
    @ObservedObject var model = IslandModel.shared

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: model.notchSize.height - 2)
            if let p = claude.permission {
                let accent = p.provider.color
                let isGemini = p.provider == .gemini
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 11) {
                        ZStack {
                            Circle().fill(accent.opacity(0.2))
                            if isGemini {
                                GeminiMark(size: 18)
                            } else {
                                ClaudeMark(size: 18)
                            }
                        }
                        .frame(width: 34, height: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                let headText: String = {
                                    if p.waiting { return tr("Claude wartet auf dich") }
                                    if isGemini {
                                        return p.kind == .question ? tr("Gemini fragt") : tr("Gemini braucht deine Erlaubnis")
                                    }
                                    return p.kind == .question ? tr("Claude fragt") : tr("Claude braucht deine Erlaubnis")
                                }()
                                Text(headText + (p.source.isEmpty ? "" : " · " + p.source))
                                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(accent)
                                    .lineLimit(1)
                                if claude.queueCount > 1 {
                                    Button { claude.cyclePrompt() } label: {
                                        Text(tr("\(claude.queueCount) offen")).font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.black).padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(Capsule().fill(accent))
                                    }
                                    .buttonStyle(PressableStyle())
                                    .help(tr("Nächste offene Anfrage zeigen"))
                                }
                                if !p.progress.isEmpty {
                                    Text(p.progress).font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(Color.dim)
                                }
                            }
                            Text(p.title).font(.system(size: 13.5, weight: .semibold)).lineLimit(2)
                            if !p.detail.isEmpty {
                                Text(p.detail).font(.system(size: 11.5)).foregroundStyle(Color.dim).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                        Button { claude.openClaudeForPermission() } label: {
                            Image(systemName: "arrow.up.forward.app").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.dim).frame(width: 24, height: 24)
                        }
                        .buttonStyle(PressableStyle())
                        .help(p.kind == .question ? tr("Im Chat antworten") : tr("Zum Chat"))
                    }
                    if p.kind == .question {
                        VStack(spacing: 5) {
                            ForEach(p.options.filter { $0.role == .other }) { o in
                                Button { claude.respond(o) } label: {
                                    HStack(spacing: 9) {
                                        if p.multi {
                                            Image(systemName: o.checked ? "checkmark.square.fill" : "square")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(o.checked ? accent : Color.dim)
                                                .frame(width: 18, height: 18)
                                        } else {
                                            Text("\(o.id + 1)")
                                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                                .foregroundStyle(accent)
                                                .frame(width: 18, height: 18)
                                                .background(Circle().fill(accent.opacity(0.18)))
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(o.label).font(.system(size: 12.5, weight: .semibold)).lineLimit(o.detail.isEmpty ? 2 : 1)
                                            if !o.detail.isEmpty {
                                                Text(o.detail).font(.system(size: 10.5)).foregroundStyle(Color.dim).lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                        if !p.multi {
                                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.dim)
                                        }
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.08)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressableStyle())
                            }
                            if p.allowsText {
                                CodeAnswerField(promptKey: p.key + p.progress, accent: accent)
                            }
                            let actions = p.options.filter { $0.role != .other }
                            if !actions.isEmpty {
                                HStack(spacing: 8) {
                                    if !p.allowsText {
                                        Text(tr("Eigene Antwort: Pfeil oben rechts")).font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.35))
                                    }
                                    Spacer(minLength: 0)
                                    ForEach(actions) { o in
                                        Button { claude.respond(o) } label: {
                                            Text(o.label).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                                                .foregroundStyle(o.role == .allow ? Color.black : Color.white.opacity(0.75))
                                                .padding(.horizontal, 12).padding(.vertical, 6)
                                                .background(Capsule().fill(o.role == .allow ? accent : Color.white.opacity(0.12)))
                                                .contentShape(Capsule())
                                        }
                                        .buttonStyle(PressableStyle())
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            ForEach(p.options) { o in
                                Button { claude.respond(o) } label: {
                                    Text(o.label)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                        .foregroundStyle(fg(o.role))
                                        .padding(.horizontal, 14).padding(.vertical, 8)
                                        .background(Capsule().fill(bg(o.role, accent: accent)))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(PressableStyle())
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }
    }

    private func bg(_ r: PermissionPrompt.Option.Role, accent: Color) -> Color {
        switch r {
        case .deny: return Color.white.opacity(0.12)
        case .allow: return Color.white
        case .always: return accent
        case .other: return Color.white.opacity(0.12)
        }
    }

    private func fg(_ r: PermissionPrompt.Option.Role) -> Color {
        switch r {
        case .deny: return Color(red: 1, green: 0.45, blue: 0.42)
        case .allow: return .black
        case .always: return .black
        case .other: return .white
        }
    }
}


/// Freitext-Antwort auf eine Rückfrage aus Claude Code (funktioniert auch mit Diktat, z. B. Wispr Flow).
struct CodeAnswerField: View {
    let promptKey: String
    var accent: Color = .claude
    @ObservedObject var model = IslandModel.shared
    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var previousApp: NSRunningApplication?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.cursor").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.dim)
            TextField(tr("Eigene Antwort …"), text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($focused)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 17))
                    .foregroundStyle(text.trimmingCharacters(in: .whitespaces).isEmpty ? Color.white.opacity(0.25) : accent)
            }
            .buttonStyle(.plain)
            .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(focused ? accent.opacity(0.7) : Color.clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { focus() }
        .onChange(of: promptKey) { _, _ in text = "" }
    }

    private func focus() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier { previousApp = front }
        model.hostView?.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focused = true }
    }

    private func send() {
        let t = text
        text = ""
        ClaudeService.shared.respondText(t)
        // Fokus an die App zurückgeben, in der du vorher warst
        previousApp?.activate()
        previousApp = nil
    }
}

/// Neuere Claude-Versionen reagieren nicht immer auf AXPress (die Knöpfe hören auf Zeiger-Ereignisse).
/// Dann wird – kurz und für dich fast unsichtbar – ein echter Mausklick auf den Knopf ausgeführt:
/// Claude-Fenster nach vorn, klicken, Mauszeiger und vorherige App zurück.
enum AXClicker {
    static func frame(of el: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv, CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        guard s.width > 2, s.height > 2 else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// `completion(true)`, wenn geklickt wurde; `false`, wenn der Knopf keine Position hat (dann passiert gar nichts:
    /// kein Fensterwechsel, kein Mauszeiger-Sprung).
    static func click(_ el: AXUIElement, window: AXUIElement?, bundleID: String = Const.claudeBundle, completion: ((Bool) -> Void)? = nil) {
        guard AXIsProcessTrusted() else { completion?(false); return }
        let previous = NSWorkspace.shared.frontmostApplication
        _ = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
        guard frame(of: el) != nil else {
            DevBridge.log("Mausklick: Knopf hat keine Position")
            completion?(false)
            return
        }
        if let window {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard let r = frame(of: el) else { DevBridge.log("Mausklick: Knopf hat keine Position"); completion?(false); return }
            let pt = CGPoint(x: r.midX, y: r.midY)
            let oldPos = CGEvent(source: nil)?.location
            let src = CGEventSource(stateID: .hidSystemState)
            for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: pt, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                e?.post(tap: .cghidEventTap)
                usleep(type == .leftMouseDown ? 60_000 : 20_000)
            }
            DevBridge.log("Mausklick auf \(Int(pt.x)),\(Int(pt.y))")
            if let oldPos { CGWarpMouseCursorPosition(oldPos); CGAssociateMouseAndMouseCursorPosition(1) }
            completion?(true)
            // Vorherige App wieder nach vorn (außer es war die Ziel-App selbst oder die Insel)
            if let previous, previous.bundleIdentifier != bundleID,
               previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { previous.activate() }
            }
        }
    }
}
