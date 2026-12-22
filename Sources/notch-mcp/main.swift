import Foundation

// notch-mcp – kleine Brücke zwischen Claude / Gemini / Antigravity und der Notch-Island-App.
//   • ohne Argumente (oder --provider gemini): MCP-Server (stdio)
//   • --install-claude / --install-claude-code: verbindet Claude Desktop bzw. Claude Code
//   • --install-antigravity / --install-gemini-cli: verbindet Antigravity bzw. Gemini CLI
//   • --hook <…>: für Claude-Code-, Antigravity- und Gemini-CLI-Hooks
//   • --send '<json>': schickt eine beliebige Meldung an die App

let noteName = Notification.Name("notchisland.activity")

/// Nächsthöherer Elternprozess oberhalb kurzlebiger Shell-Wrapper (`/bin/sh -c`), damit die App
/// prüfen kann, ob das Terminal bzw. der CLI-Prozess noch lebt, und ihn nach vorn holen kann.
func callerProcessPid() -> Int {
    func parentPid(of pid: Int) -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, Int32(pid)]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let ppid = Int(info.kp_eproc.e_ppid)
        return ppid > 1 ? ppid : nil
    }
    func procName(of pid: Int) -> String {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, Int32(pid)]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return "" }
        return withUnsafePointer(to: &info.kp_proc.p_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
        }
    }
    let ppid = Int(getppid())
    guard ppid > 1 else { return Int(getpid()) }
    let name = procName(of: ppid)
    if ["sh", "bash", "zsh", "dash"].contains(name), let grand = parentPid(of: ppid) {
        return grand
    }
    return ppid
}

func flattenSingleLine(_ raw: String, limit: Int = 240) -> String? {
    let flat = raw
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
        .split(separator: " ", omittingEmptySubsequences: true)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return flat.isEmpty ? nil : String(flat.prefix(limit))
}

func describeToolCall(name: String, args: [String: Any]) -> String {
    var arg = ""
    for key in ["toolSummary", "description", "CommandLine", "command", "Path", "file_path", "path", "query", "pattern", "url", "Role", "Prompt", "prompt"] {
        if let v = args[key] as? String, !v.isEmpty { arg = v; break }
    }
    for pathKey in ["Path", "file_path", "path"] {
        if let p = args[pathKey] as? String, !p.isEmpty { arg = (p as NSString).lastPathComponent; break }
    }
    if let flat = flattenSingleLine(arg, limit: 70) {
        return "\(name) · \(flat)"
    }
    return name
}

func post(_ dict: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: dict),
          let s = String(data: data, encoding: .utf8) else { return }
    DistributedNotificationCenter.default().postNotificationName(noteName, object: s, userInfo: nil, deliverImmediately: true)
}

/// So lange darf eine Freigabe von Claude Code offen bleiben. Der Dialog im Terminal steht währenddessen genauso da.
/// Rückfragen bleiben bei 10 Minuten: Sie erscheinen im Terminal erst, wenn der Hook sie zurückgibt.
let permissionWait = 6 * 3600

func err(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

let args = CommandLine.arguments

// MARK: Installation

if args.contains("--install-claude") {
    let exe = URL(fileURLWithPath: args[0]).standardizedFileURL.resolvingSymlinksInPath().path
    let cfgURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    try? FileManager.default.createDirectory(at: cfgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    var cfg: [String: Any] = [:]
    if let raw = try? Data(contentsOf: cfgURL), !raw.isEmpty {
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            print("FEHLER: \(cfgURL.path) ist kein gültiges JSON.")
            exit(1)
        }
        cfg = obj
        try? raw.write(to: cfgURL.appendingPathExtension("backup"))
    }
    var servers = cfg["mcpServers"] as? [String: Any] ?? [:]
    servers["notch-island"] = ["command": exe, "args": [String]()]
    cfg["mcpServers"] = servers
    do {
        let out = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: cfgURL, options: .atomic)
        print("✓ Claude-Verbindung eingetragen: \(cfgURL.path)")
        exit(0)
    } catch {
        print("FEHLER beim Schreiben: \(error)")
        exit(1)
    }
}

// MARK: Claude Code einrichten (Hooks in ~/.claude/settings.json eintragen)

if args.contains("--install-claude-code") {
    let exe = URL(fileURLWithPath: args[0]).standardizedFileURL.resolvingSymlinksInPath().path
    let cmd = exe.replacingOccurrences(of: " ", with: "\\ ")
    let url = ProcessInfo.processInfo.environment["NOTCH_CLAUDE_SETTINGS"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var cfg: [String: Any] = [:]
    if let raw = try? Data(contentsOf: url), !raw.isEmpty {
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            print("FEHLER: \(url.path) ist kein gültiges JSON – bitte von Hand prüfen.")
            exit(1)
        }
        cfg = obj
        try? raw.write(to: url.appendingPathExtension("backup"))
    }
    var hooks = cfg["hooks"] as? [String: Any] ?? [:]
    // (Ereignis, Argument, Timeout, Matcher)
    var wanted: [(String, String, Int?, String?)] = [("PermissionRequest", "permission", permissionWait, nil),
                                                     ("PreToolUse", "question", 600, "AskUserQuestion")]
    // Ampel pro Session – außer es läuft schon ein eigener Status-Hook (notch-hook.py), sonst zählt alles doppelt
    let ownStatusHook = (hooks.values.compactMap { $0 as? [[String: Any]] }.joined()).contains { group in
        (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String ?? "").contains("notch-hook.py") }
    }
    if !ownStatusHook {
        for event in ["SessionStart", "UserPromptSubmit", "Notification", "Stop", "StopFailure",
                      "SessionEnd", "SubagentStart", "SubagentStop"] {
            wanted.append((event, "session \(event)", 5, nil))
        }
    }
    // Alte Notch-Island-Einträge überall entfernen (auch frühere Status-Hooks wie PreToolUse Agent|Task)
    for event in ["SessionStart", "UserPromptSubmit", "Notification", "Stop", "StopFailure",
                  "SessionEnd", "SubagentStart", "SubagentStop", "PermissionRequest", "PreToolUse"] {
        var list = hooks[event] as? [[String: Any]] ?? []
        list = list.filter { group in
            let hs = group["hooks"] as? [[String: Any]] ?? []
            return !hs.contains { ($0["command"] as? String ?? "").contains("notch-mcp") }
        }
        if list.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = list }
    }
    for (event, arg, timeout, matcher) in wanted {
        var list = hooks[event] as? [[String: Any]] ?? []
        var h: [String: Any] = ["type": "command", "command": "\(cmd) --hook \(arg)"]
        if let timeout { h["timeout"] = timeout }
        var group: [String: Any] = ["hooks": [h]]
        if let matcher { group["matcher"] = matcher }
        list.append(group)
        hooks[event] = list
    }
    cfg["hooks"] = hooks
    do {
        let out = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: url, options: .atomic)
        print("✓ Claude Code verbunden: \(url.path)")
        exit(0)
    } catch {
        print("FEHLER beim Schreiben: \(error)")
        exit(1)
    }
}

// MARK: Antigravity einrichten (~/.gemini/config/hooks.json + mcp_config.json)

if args.contains("--install-antigravity") {
    let exe = URL(fileURLWithPath: args[0]).standardizedFileURL.resolvingSymlinksInPath().path
    let cmd = exe.replacingOccurrences(of: " ", with: "\\ ")
    let home = FileManager.default.homeDirectoryForCurrentUser
    let hooksURL = ProcessInfo.processInfo.environment["NOTCH_ANTIGRAVITY_HOOKS"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent(".gemini/config/hooks.json")
    let mcpURL = ProcessInfo.processInfo.environment["NOTCH_ANTIGRAVITY_MCP"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent(".gemini/config/mcp_config.json")

    try? FileManager.default.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: mcpURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    // 1) MCP-Server eintragen
    var mcpCfg: [String: Any] = [:]
    if let raw = try? Data(contentsOf: mcpURL), !raw.isEmpty {
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            print("FEHLER: \(mcpURL.path) ist kein gültiges JSON.")
            exit(1)
        }
        mcpCfg = obj
        try? raw.write(to: mcpURL.appendingPathExtension("backup"))
    }
    var servers = mcpCfg["mcpServers"] as? [String: Any] ?? [:]
    servers["notch-island"] = ["command": exe, "args": ["--provider", "gemini"]]
    mcpCfg["mcpServers"] = servers

    // 2) Lifecycle-Hooks eintragen
    var hooksCfg: [String: Any] = [:]
    if let raw = try? Data(contentsOf: hooksURL), !raw.isEmpty {
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            print("FEHLER: \(hooksURL.path) ist kein gültiges JSON.")
            exit(1)
        }
        hooksCfg = obj
        try? raw.write(to: hooksURL.appendingPathExtension("backup"))
    }
    hooksCfg["notch-island"] = [
        "enabled": true,
        "SessionStart": [
            ["type": "command", "command": "\(cmd) --hook antigravity SessionStart", "timeout": 5],
        ],
        "PreInvocation": [
            ["type": "command", "command": "\(cmd) --hook antigravity PreInvocation", "timeout": 5],
        ],
        "PreToolUse": [
            [
                "matcher": "ask_question",
                "hooks": [["type": "command", "command": "\(cmd) --hook antigravity-question", "timeout": 600]],
            ],
            [
                "matcher": "run_command",
                "hooks": [["type": "command", "command": "\(cmd) --hook antigravity-permission", "timeout": 600]],
            ],
        ],
        "PostToolUse": [
            [
                "matcher": ".*",
                "hooks": [["type": "command", "command": "\(cmd) --hook antigravity PostToolUse", "timeout": 5]],
            ],
        ],
        "Stop": [
            ["type": "command", "command": "\(cmd) --hook antigravity Stop", "timeout": 5],
        ],
    ] as [String: Any]

    do {
        let mcpOut = try JSONSerialization.data(withJSONObject: mcpCfg, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try mcpOut.write(to: mcpURL, options: .atomic)
        let hooksOut = try JSONSerialization.data(withJSONObject: hooksCfg, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try hooksOut.write(to: hooksURL, options: .atomic)
        print("✓ Antigravity verbunden: \(hooksURL.path)")
        exit(0)
    } catch {
        print("FEHLER beim Schreiben: \(error)")
        exit(1)
    }
}

// MARK: Gemini CLI einrichten (~/.gemini/settings.json)

if args.contains("--install-gemini-cli") {
    let exe = URL(fileURLWithPath: args[0]).standardizedFileURL.resolvingSymlinksInPath().path
    let cmd = exe.replacingOccurrences(of: " ", with: "\\ ")
    let url = ProcessInfo.processInfo.environment["NOTCH_GEMINI_SETTINGS"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/settings.json")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

    var cfg: [String: Any] = [:]
    if let raw = try? Data(contentsOf: url), !raw.isEmpty {
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            print("FEHLER: \(url.path) ist kein gültiges JSON.")
            exit(1)
        }
        cfg = obj
        try? raw.write(to: url.appendingPathExtension("backup"))
    }

    var servers = cfg["mcpServers"] as? [String: Any] ?? [:]
    servers["notch-island"] = ["command": exe, "args": ["--provider", "gemini"]]
    cfg["mcpServers"] = servers

    var hooks = cfg["hooks"] as? [String: Any] ?? [:]
    let geminiEvents = ["SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "Notification", "AfterAgent", "SessionEnd"]
    for event in geminiEvents {
        var list = hooks[event] as? [[String: Any]] ?? []
        list = list.filter { group in
            let hs = group["hooks"] as? [[String: Any]] ?? []
            return !hs.contains { ($0["command"] as? String ?? "").contains("notch-mcp") }
        }
        if list.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = list }
    }

    // In Gemini CLI sind Hook-Timeouts in Millisekunden angegeben (5000 = 5 s, 600000 = 10 Min).
    let wanted: [(String, String, Int, String)] = [
        ("SessionStart", "gemini-cli SessionStart", 5_000, "*"),
        ("BeforeAgent", "gemini-cli BeforeAgent", 5_000, "*"),
        ("BeforeTool", "gemini-cli-permission", 600_000, "run_shell_command|write_file|replace"),
        ("AfterTool", "gemini-cli AfterTool", 5_000, "*"),
        ("Notification", "gemini-cli Notification", 5_000, "*"),
        ("AfterAgent", "gemini-cli AfterAgent", 5_000, "*"),
        ("SessionEnd", "gemini-cli SessionEnd", 5_000, "*"),
    ]
    for (event, arg, timeoutMs, matcher) in wanted {
        var list = hooks[event] as? [[String: Any]] ?? []
        let h: [String: Any] = [
            "name": "notch-island-\(event.lowercased())",
            "type": "command",
            "command": "\(cmd) --hook \(arg)",
            "timeout": timeoutMs,
        ]
        list.append(["matcher": matcher, "hooks": [h]])
        hooks[event] = list
    }
    cfg["hooks"] = hooks

    do {
        let out = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: url, options: .atomic)
        print("✓ Gemini CLI verbunden: \(url.path)")
        exit(0)
    } catch {
        print("FEHLER beim Schreiben: \(error)")
        exit(1)
    }
}

// MARK: Claude-Code-Hooks
//
// Beide Hooks halten die Anfrage im Terminal zurück, bis in der Notch geantwortet wird.
// Läuft die App nicht, bestätigt sie die Anfrage nicht binnen 3 s, antwortet niemand oder kommt
// „Im Terminal“, endet der Hook ohne Ausgabe → Claude Code fragt wie gewohnt im Terminal.

let hookDir: URL = {
    if let custom = ProcessInfo.processInfo.environment["NOTCH_HOOK_DIR"], !custom.isEmpty {
        return URL(fileURLWithPath: custom)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/NotchIsland/hook")
}()

func readHookInput() -> [String: Any] {
    guard isatty(fileno(stdin)) == 0 else { return [:] }
    return (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as? [String: Any]) ?? [:]
}

/// Anfrage ablegen, App benachrichtigen, auf Antwortdatei warten. nil = an das Terminal zurückgeben.
func waitForNotch(kind: String, request: [String: Any], seconds: TimeInterval = 590) -> Data? {
    let id = UUID().uuidString
    // Privater Austauschordner (nur dieser Benutzer); Inhalt der Anfrage nie systemweit verschicken
    try? FileManager.default.createDirectory(at: hookDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let reqURL = hookDir.appendingPathComponent("req-\(id).json")
    let ansURL = hookDir.appendingPathComponent("ans-\(id)")
    let seenURL = hookDir.appendingPathComponent("seen-\(id)")
    var req = request
    req["pid"] = Int(getpid())
    req["kind"] = kind
    let provider = (request["provider"] as? String) ?? "claude"
    guard let data = try? JSONSerialization.data(withJSONObject: req) else { return nil }
    FileManager.default.createFile(atPath: reqURL.path, contents: data, attributes: [.posixPermissions: 0o600])
    defer {
        for u in [reqURL, ansURL, seenURL] { try? FileManager.default.removeItem(at: u) }
    }
    post(["kind": kind, "id": id, "provider": provider])
    var answer: Data?
    let start = Date()
    let deadline = start.addingTimeInterval(seconds)
    while answer == nil && Date() < deadline {
        // Nach einer Minute seltener nachsehen – eine Freigabe darf stundenlang offen bleiben
        RunLoop.current.run(until: Date().addingTimeInterval(Date().timeIntervalSince(start) < 60 ? 0.15 : 0.5))
        if getppid() == 1 { break }   // Claude Code wurde beendet, niemand wartet mehr auf die Antwort
        if let d = try? Data(contentsOf: ansURL), !d.isEmpty { answer = d; break }
        // App läuft nicht oder hat die Anfrage nicht angenommen → sofort ans Terminal / an die App zurück
        if Date().timeIntervalSince(start) > 3 && !FileManager.default.fileExists(atPath: seenURL.path) { break }
    }
    if answer == nil {
        post(["kind": "permission_cancel", "id": id, "provider": provider])
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }
    return answer
}

func emit(_ out: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: out) { FileHandle.standardOutput.write(data) }
}

// PermissionRequest: Erlauben / Immer erlauben / Ablehnen
if args.contains("--hook"), args.contains("permission") {
    let input = readHookInput()
    let tool = input["tool_name"] as? String ?? "Tool"
    // Rückfragen und Plan-Freigaben haben eigene Dialoge im Terminal
    if tool == "AskUserQuestion" || tool == "ExitPlanMode" { exit(0) }
    let ti = input["tool_input"] as? [String: Any] ?? [:]
    let what = (ti["command"] as? String) ?? (ti["file_path"] as? String) ?? (ti["url"] as? String)
        ?? (ti["pattern"] as? String) ?? (ti["description"] as? String) ?? ""
    let suggestions = (input["permission_suggestions"] as? [[String: Any]] ?? []).filter {
        ($0["type"] as? String) != "setMode" || ($0["mode"] as? String) != "bypassPermissions"
    }
    let req: [String: Any] = ["tool": tool, "detail": String(what.prefix(400)),
                              "description": ti["description"] as? String ?? "",
                              "sessionId": input["session_id"] as? String ?? "",
                              "cwd": input["cwd"] as? String ?? "",
                              "suggestions": suggestions]
    guard let raw = waitForNotch(kind: "permission", request: req, seconds: TimeInterval(permissionWait - 60)),
          let decision = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          ["allow", "always", "deny"].contains(decision) else { exit(0) }
    var dec: [String: Any] = ["behavior": decision == "deny" ? "deny" : "allow"]
    if decision == "deny" { dec["message"] = "In der Notch abgelehnt" }
    if decision == "always", !suggestions.isEmpty { dec["updatedPermissions"] = suggestions }
    emit(["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": dec]])
    exit(0)
}

// PreToolUse für AskUserQuestion: Fragen in der Notch beantworten
if args.contains("--hook"), args.contains("question") {
    let input = readHookInput()
    guard (input["tool_name"] as? String) == "AskUserQuestion",
          let ti = input["tool_input"] as? [String: Any],
          let questions = ti["questions"] as? [[String: Any]], !questions.isEmpty else { exit(0) }
    let req: [String: Any] = ["questions": questions,
                              "sessionId": input["session_id"] as? String ?? "",
                              "cwd": input["cwd"] as? String ?? ""]
    guard let raw = waitForNotch(kind: "question", request: req),
          let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
          let answers = obj["answers"] as? [String: String], !answers.isEmpty else { exit(0) }
    var updated = ti
    updated["answers"] = answers
    emit(["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": updated]])
    exit(0)
}

// Ampel pro Session: schreibt ~/.claude/notch/sessions/<id>.json, die App liest den Ordner.
// Ereignisse: SessionStart, UserPromptSubmit, Notification, Stop, SessionEnd,
//             SubagentStart (PreToolUse für Agent/Task), SubagentStop
if let i = args.firstIndex(of: "--hook"), args.count > i + 1, args[i + 1] == "session" {
    let input = readHookInput()
    let event = args.count > i + 2 ? args[i + 2] : (input["hook_event_name"] as? String ?? "")
    let sessionId = input["session_id"] as? String ?? "unknown"
    guard sessionId.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else { exit(0) }
    let cwd = input["cwd"] as? String ?? FileManager.default.currentDirectoryPath
    // NOTCH_SESSIONS_DIR nur für Tests (die App räumt Dateien ohne lebende Session sofort weg)
    let dir = ProcessInfo.processInfo.environment["NOTCH_SESSIONS_DIR"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/notch/sessions")
    let file = dir.appendingPathComponent(sessionId + ".json")
    if event == "SessionEnd" { try? FileManager.default.removeItem(at: file); exit(0) }

    let previous = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    var subagents = (previous["subagents"] as? NSNumber)?.intValue ?? 0
    var mainStopped = previous["mainStopped"] as? Bool ?? false
    var message = String((input["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    var prompt = previous["prompt"] as? String
    var needsAnswer = previous["needsAnswer"] as? Bool ?? false
    let status: String
    switch event {
    case "SessionStart":
        status = "ready"; subagents = 0; mainStopped = false; prompt = nil
    case "UserPromptSubmit":
        // Ein neuer Turn startet sauber – heilt auch einen verrutschten Zähler
        status = "working"; subagents = 0; mainStopped = false
        if let rawPrompt = input["prompt"] as? String {
            let flat = rawPrompt
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .split(separator: " ", omittingEmptySubsequences: true)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !flat.isEmpty { prompt = String(flat.prefix(240)) }
        }
    case "Notification":
        let ntype = (input["notification_type"] as? String ?? "").lowercased()
        let nonBlockingTypes: Set<String> = [
            "idle_prompt", "agent_completed", "auth_success", "auth_storage_failure",
            "computer_use_enter", "computer_use_exit", "plugin_notification", "push_notification"
        ]
        if ntype == "elicitation_complete" || ntype == "elicitation_response" {
            // Rückfrage/Elicitation wurde beantwortet → Arbeit läuft weiter
            status = (mainStopped && subagents == 0) ? "done" : "working"
        } else if nonBlockingTypes.contains(ntype) {
            status = previous["status"] as? String ?? ((mainStopped && subagents == 0) ? "done" : "ready")
        } else {
            // Nach 60 s Leerlauf schickt Claude auch einen Hinweis – das ist keine Frage, fertig bleibt grün
            let idleNudge = message.lowercased().contains("waiting for your input")
            status = (idleNudge && mainStopped && subagents == 0) ? (previous["status"] as? String ?? "done") : "blocked"
            if status == "blocked" { needsAnswer = !idleNudge }
        }
    case "SubagentStart":
        subagents += 1; status = "working"
    case "SubagentStop":
        subagents = max(0, subagents - 1)
        // Ein fertiger Subagent darf eine offene Frage nicht verdecken
        status = (previous["status"] as? String) == "blocked" ? "blocked" : ((mainStopped && subagents == 0) ? "done" : "working")
    case "Stop":
        mainStopped = true; status = subagents == 0 ? "done" : "working"
    case "StopFailure":
        // API-/Rate-Limit-Abbruch: Turn ist vorbei, Session nicht dauerhaft auf „arbeitet“ stehen lassen
        mainStopped = true; subagents = 0; status = "blocked"; needsAnswer = false
        if message.isEmpty {
            let errText = (input["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            message = errText.isEmpty ? "API error" : String(errText.prefix(200))
        }
    default:
        exit(0)
    }
    let stamp: String = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.string(from: Date())
    }()
    var record: [String: Any] = [
        "sessionId": sessionId, "status": status,
        "project": (cwd as NSString).lastPathComponent.isEmpty ? cwd : (cwd as NSString).lastPathComponent,
        "cwd": cwd, "startedAt": previous["startedAt"] as? String ?? stamp, "updatedAt": stamp,
        "subagents": subagents, "mainStopped": mainStopped,
    ]
    if let prompt, !prompt.isEmpty { record["prompt"] = prompt }
    // Nur eine blockierte Session zeigt eine Meldung, und die überlebt Folge-Ereignisse
    if status == "blocked" {
        let m = message.isEmpty ? (previous["message"] as? String ?? "") : message
        if !m.isEmpty { record["message"] = m }
        if needsAnswer { record["needsAnswer"] = true }
    }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let data = try? JSONSerialization.data(withJSONObject: record) {
        let tmp = file.appendingPathExtension("tmp")
        if FileManager.default.createFile(atPath: tmp.path, contents: data) {
            _ = rename(tmp.path, file.path)   // atomar ersetzen
        }
    }
    exit(0)
}

// MARK: Gemini- & Antigravity-Hooks (~/.gemini/notch/sessions/<id>.json)

func geminiSessionsDir() -> URL {
    if let custom = ProcessInfo.processInfo.environment["NOTCH_GEMINI_SESSIONS_DIR"], !custom.isEmpty {
        return URL(fileURLWithPath: custom)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/notch/sessions")
}

func writeAtomicJSON(_ record: [String: Any], to file: URL) {
    let dir = file.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    guard let data = try? JSONSerialization.data(withJSONObject: record) else { return }
    let tmp = file.appendingPathExtension("tmp")
    if FileManager.default.createFile(atPath: tmp.path, contents: data) {
        _ = rename(tmp.path, file.path)
    }
}

func isoTimestampNow() -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: Date())
}

// Antigravity PreToolUse für run_command: fragt nur bei BypassSandbox=true in der Notch
if args.contains("--hook"), args.contains("antigravity-permission") {
    let input = readHookInput()
    let rawId = (input["conversationId"] as? String) ?? ""
    let tc = input["toolCall"] as? [String: Any] ?? [:]
    let toolName = tc["name"] as? String ?? "run_command"
    let toolArgs = tc["args"] as? [String: Any] ?? [:]
    let cmdLine = (toolArgs["CommandLine"] as? String) ?? ""
    let summary = (toolArgs["toolSummary"] as? String) ?? ""
    let bypass = (toolArgs["BypassSandbox"] as? Bool) == true
    let cwd = (input["cwd"] as? String)
        ?? ((input["workspacePaths"] as? [String])?.first)
        ?? FileManager.default.currentDirectoryPath

    var approvedPrefixes: [String] = []
    if rawId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil {
        let sessionId = "agy-" + rawId
        let file = geminiSessionsDir().appendingPathComponent(sessionId + ".json")
        var prev = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        approvedPrefixes = prev["approvedPrefixes"] as? [String] ?? []
        let stamp = isoTimestampNow()
        prev["sessionId"] = sessionId
        prev["kind"] = "antigravity"
        prev["status"] = prev["status"] as? String ?? "working"
        prev["cwd"] = cwd
        prev["project"] = (cwd as NSString).lastPathComponent.isEmpty ? "Antigravity" : (cwd as NSString).lastPathComponent
        prev["startedAt"] = prev["startedAt"] as? String ?? stamp
        prev["updatedAt"] = stamp
        prev["pid"] = callerProcessPid()
        prev["tool"] = describeToolCall(name: toolName, args: toolArgs)
        if let tp = input["transcriptPath"] as? String, !tp.isEmpty { prev["transcriptPath"] = tp }
        if let lu = (input["lastUserInput"] as? String).flatMap({ flattenSingleLine($0) }) { prev["prompt"] = lu }
        writeAtomicJSON(prev, to: file)
    }

    // Normale Sandbox-Befehle: Antigravity verlangt in PreToolUse immer das Pflichtfeld `decision`
    // (ein leeres `{}` wertet Antigravity als Ablehnung!).
    guard bypass else {
        emit(["decision": "allow"])
        exit(0)
    }

    let prefix = cmdLine.split(separator: " ").prefix(2).joined(separator: " ")
    if !prefix.isEmpty, approvedPrefixes.contains(prefix) {
        emit(["decision": "allow"])
        exit(0)
    }

    let suggestions: [[String: Any]] = prefix.isEmpty ? [] : [
        ["type": "addRules", "rules": [["toolName": "command", "ruleContent": "\(prefix)*"]]],
    ]
    let req: [String: Any] = [
        "provider": "gemini",
        "handbackLabel": "In Antigravity",
        "tool": toolName,
        "detail": String(cmdLine.prefix(400)),
        "description": summary,
        "sessionId": rawId.isEmpty ? "" : "agy-" + rawId,
        "cwd": cwd,
        "suggestions": suggestions,
    ]
    // Keine Antwort (App läuft nicht / Zeit um) oder „In Antigravity“ → ausdrücklich in Antigravity nachfragen lassen.
    guard let raw = waitForNotch(kind: "permission", request: req),
          let decision = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          ["allow", "always", "deny"].contains(decision)
    else {
        emit(["decision": "ask"])
        exit(0)
    }

    if decision == "deny" {
        emit(["decision": "deny", "reason": "In Notch Island abgelehnt"])
    } else if decision == "always", !prefix.isEmpty {
        if rawId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil {
            let file = geminiSessionsDir().appendingPathComponent("agy-\(rawId).json")
            if var prev = (try? Data(contentsOf: file)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                var list = prev["approvedPrefixes"] as? [String] ?? []
                if !list.contains(prefix) { list.append(prefix) }
                prev["approvedPrefixes"] = list
                writeAtomicJSON(prev, to: file)
            }
        }
        emit(["decision": "allow", "permissionOverrides": ["command(\(prefix))"]])
    } else {
        emit(["decision": "allow"])
    }
    exit(0)
}

// Antigravity PreToolUse für ask_question: Multiple-Choice- und Freitext-Fragen in der Notch beantworten
if args.contains("--hook"), args.contains("antigravity-question") {
    let input = readHookInput()
    let rawId = (input["conversationId"] as? String) ?? ""
    let tc = input["toolCall"] as? [String: Any] ?? [:]
    let toolArgs = tc["args"] as? [String: Any] ?? [:]
    let rawQuestions = toolArgs["questions"] as? [[String: Any]] ?? []
    guard !rawQuestions.isEmpty else {
        emit(["decision": "allow"])
        exit(0)
    }
    let mappedQuestions: [[String: Any]] = rawQuestions.compactMap { q in
        guard let text = q["question"] as? String else { return nil }
        let opts: [[String: Any]] = (q["options"] as? [Any] ?? []).compactMap { item in
            if let s = item as? String { return ["label": s, "description": ""] }
            if let d = item as? [String: Any], let l = d["label"] as? String {
                return ["label": l, "description": d["description"] as? String ?? ""]
            }
            return nil
        }
        return [
            "question": text,
            "header": q["header"] as? String ?? "",
            "multiSelect": (q["is_multi_select"] as? Bool) ?? (q["multiSelect"] as? Bool) ?? false,
            "options": opts,
        ]
    }
    guard !mappedQuestions.isEmpty else {
        emit(["decision": "allow"])
        exit(0)
    }
    let cwd = (input["cwd"] as? String)
        ?? ((input["workspacePaths"] as? [String])?.first)
        ?? FileManager.default.currentDirectoryPath
    let validId = rawId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    let firstQuestion = (mappedQuestions.first?["question"] as? String).flatMap { flattenSingleLine($0, limit: 160) }
    if validId {
        let sessionId = "agy-" + rawId
        let file = geminiSessionsDir().appendingPathComponent(sessionId + ".json")
        var prev = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let stamp = isoTimestampNow()
        prev["sessionId"] = sessionId
        prev["kind"] = "antigravity"
        prev["status"] = "blocked"
        prev["cwd"] = cwd
        prev["project"] = (cwd as NSString).lastPathComponent.isEmpty ? "Antigravity" : (cwd as NSString).lastPathComponent
        prev["startedAt"] = prev["startedAt"] as? String ?? stamp
        prev["updatedAt"] = stamp
        prev["pid"] = callerProcessPid()
        if let firstQuestion { prev["message"] = firstQuestion }
        if let tp = input["transcriptPath"] as? String, !tp.isEmpty { prev["transcriptPath"] = tp }
        if let lu = (input["lastUserInput"] as? String).flatMap({ flattenSingleLine($0) }) { prev["prompt"] = lu }
        writeAtomicJSON(prev, to: file)
    }
    let req: [String: Any] = [
        "provider": "gemini",
        "handbackLabel": "In Antigravity",
        "questions": mappedQuestions,
        "sessionId": rawId.isEmpty ? "" : "agy-" + rawId,
        "cwd": cwd,
    ]
    guard let raw = waitForNotch(kind: "question", request: req),
          let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
          let answers = obj["answers"] as? [String: String], !answers.isEmpty
    else {
        emit(["decision": "allow"])
        exit(0)
    }
    if validId {
        let file = geminiSessionsDir().appendingPathComponent("agy-\(rawId).json")
        if var prev = (try? Data(contentsOf: file)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
            prev["status"] = "working"
            prev.removeValue(forKey: "message")
            prev["updatedAt"] = isoTimestampNow()
            writeAtomicJSON(prev, to: file)
        }
    }
    let lines = mappedQuestions.compactMap { q -> String? in
        guard let text = q["question"] as? String, let ans = answers[text] else { return nil }
        return "- \(text): \(ans)"
    }
    emit([
        "decision": "deny",
        "reason": "User answered directly in Notch Island (no need to re-ask):\n" + lines.joined(separator: "\n"),
    ])
    exit(0)
}

// Antigravity Lifecycle-Hooks: SessionStart, PreInvocation, PostToolUse, Stop
if let i = args.firstIndex(of: "--hook"), args.count > i + 1, args[i + 1] == "antigravity" {
    let input = readHookInput()
    let event = args.count > i + 2 ? args[i + 2] : (input["hookEventName"] as? String ?? "")
    let rawId = (input["conversationId"] as? String) ?? ""
    guard rawId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
        emit(event == "Stop" ? ["decision": "allow"] : [:])
        exit(0)
    }
    let sessionId = "agy-" + rawId
    let file = geminiSessionsDir().appendingPathComponent(sessionId + ".json")
    let prev = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    let cwd = (input["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? ((input["workspacePaths"] as? [String])?.first)
        ?? (prev["cwd"] as? String)
        ?? ""
    let projectName: String = {
        let base = (cwd as NSString).lastPathComponent
        return base.isEmpty ? "Antigravity" : base
    }()
    let stamp = isoTimestampNow()
    let prevStatus = prev["status"] as? String ?? "ready"
    let prevPrompt = prev["prompt"] as? String
    var status = prevStatus
    var prompt = prevPrompt
    var tool = prev["tool"] as? String
    var message: String?

    if let lu = (input["lastUserInput"] as? String).flatMap({ flattenSingleLine($0) }) {
        prompt = lu
    }

    switch event {
    case "SessionStart":
        status = "ready"
        tool = nil
    case "PreInvocation":
        if prevStatus != "working" || prompt != prevPrompt { tool = nil }
        status = "working"
    case "PostToolUse":
        status = "working"
        if let tc = input["toolCall"] as? [String: Any], let name = tc["name"] as? String {
            tool = describeToolCall(name: name, args: tc["args"] as? [String: Any] ?? [:])
        }
    case "Stop":
        let reason = (input["terminationReason"] as? String ?? "NO_TOOL_CALL").uppercased()
        let fullyIdle = (input["fullyIdle"] as? Bool) ?? true
        if reason == "USER_CANCELED" {
            tool = nil
            status = "ready"
        } else if ["ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED"].contains(reason) {
            tool = nil
            status = "blocked"
            let errText = (input["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            message = errText.isEmpty ? reason : String(errText.prefix(200))
        } else if !fullyIdle {
            // Hintergrund-Aufgaben/Subagenten laufen noch → weiter als „arbeitet“ anzeigen
            status = "working"
        } else {
            tool = nil
            status = "done"
        }
    default:
        break
    }

    var record: [String: Any] = [
        "sessionId": sessionId,
        "kind": "antigravity",
        "status": status,
        "project": projectName,
        "cwd": cwd,
        "startedAt": prev["startedAt"] as? String ?? stamp,
        "updatedAt": stamp,
        "pid": callerProcessPid(),
    ]
    if let prompt, !prompt.isEmpty { record["prompt"] = prompt }
    if let tool, !tool.isEmpty { record["tool"] = tool }
    if let tp = (input["transcriptPath"] as? String) ?? (prev["transcriptPath"] as? String), !tp.isEmpty {
        record["transcriptPath"] = tp
    }
    if let approved = prev["approvedPrefixes"] as? [String], !approved.isEmpty {
        record["approvedPrefixes"] = approved
    }
    if status == "blocked", let m = message ?? (prev["message"] as? String), !m.isEmpty {
        record["message"] = m
    }
    writeAtomicJSON(record, to: file)
    emit(event == "Stop" ? ["decision": "allow"] : [:])
    exit(0)
}

// Gemini CLI BeforeTool: Freigaben für Shell- und Schreib-Werkzeuge in der Notch
if args.contains("--hook"), args.contains("gemini-cli-permission") {
    let input = readHookInput()
    let rawId = (input["session_id"] as? String) ?? (input["sessionId"] as? String) ?? ""
    let toolName = (input["tool_name"] as? String) ?? (input["toolName"] as? String) ?? "Tool"
    let ti = (input["tool_input"] as? [String: Any]) ?? (input["toolInput"] as? [String: Any]) ?? [:]
    let cwd = (input["cwd"] as? String) ?? FileManager.default.currentDirectoryPath

    var approvedRules: [String] = []
    let cleanId = rawId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil ? "gcli-" + rawId : ""
    if !cleanId.isEmpty {
        let file = geminiSessionsDir().appendingPathComponent(cleanId + ".json")
        var prev = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        approvedRules = prev["approvedRules"] as? [String] ?? []
        let stamp = isoTimestampNow()
        prev["sessionId"] = cleanId
        prev["kind"] = "cli"
        prev["status"] = "working"
        prev["cwd"] = cwd
        prev["project"] = (cwd as NSString).lastPathComponent.isEmpty ? "Gemini CLI" : (cwd as NSString).lastPathComponent
        prev["startedAt"] = prev["startedAt"] as? String ?? stamp
        prev["updatedAt"] = stamp
        prev["pid"] = callerProcessPid()
        prev["tool"] = describeToolCall(name: toolName, args: ti)
        writeAtomicJSON(prev, to: file)
    }

    let what = (ti["command"] as? String) ?? (ti["file_path"] as? String) ?? (ti["path"] as? String) ?? (ti["description"] as? String) ?? ""
    let ruleKey = toolName == "run_shell_command"
        ? "\(toolName):\(what.split(separator: " ").prefix(2).joined(separator: " "))"
        : toolName
    if approvedRules.contains(ruleKey) {
        emit(["decision": "allow"])
        exit(0)
    }

    let suggestions: [[String: Any]] = [
        ["type": "addRules", "rules": [["toolName": toolName, "ruleContent": ruleKey == toolName ? "" : String(ruleKey.dropFirst(toolName.count + 1)) + "*"]]],
    ]
    let req: [String: Any] = [
        "provider": "gemini",
        "handbackLabel": "Im Terminal",
        "tool": toolName,
        "detail": String(what.prefix(400)),
        "description": ti["description"] as? String ?? "",
        "sessionId": cleanId,
        "cwd": cwd,
        "suggestions": suggestions,
    ]
    // Keine Antwort (App läuft nicht / Zeit um) oder „Im Terminal“ → ausdrücklich im Terminal nachfragen lassen.
    guard let raw = waitForNotch(kind: "permission", request: req),
          let decision = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          ["allow", "always", "deny"].contains(decision)
    else {
        emit(["decision": "ask"])
        exit(0)
    }

    if decision == "deny" {
        emit(["decision": "deny", "reason": "In Notch Island abgelehnt"])
    } else {
        if decision == "always", !cleanId.isEmpty {
            let file = geminiSessionsDir().appendingPathComponent(cleanId + ".json")
            if var prev = (try? Data(contentsOf: file)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                var list = prev["approvedRules"] as? [String] ?? []
                if !list.contains(ruleKey) { list.append(ruleKey) }
                prev["approvedRules"] = list
                writeAtomicJSON(prev, to: file)
            }
        }
        emit(["decision": "allow"])
    }
    exit(0)
}

// Gemini CLI Lifecycle-Hooks: SessionStart, BeforeAgent, AfterTool, Notification, AfterAgent, SessionEnd
if let i = args.firstIndex(of: "--hook"), args.count > i + 1, args[i + 1] == "gemini-cli" {
    let input = readHookInput()
    let event = args.count > i + 2 ? args[i + 2] : (input["hook_event_name"] as? String ?? "")
    let rawId = (input["session_id"] as? String) ?? (input["sessionId"] as? String) ?? ""
    guard rawId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
        emit([:])
        exit(0)
    }
    let sessionId = "gcli-" + rawId
    let file = geminiSessionsDir().appendingPathComponent(sessionId + ".json")
    if event == "SessionEnd" {
        try? FileManager.default.removeItem(at: file)
        emit([:])
        exit(0)
    }

    let prev = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    let cwd = (input["cwd"] as? String) ?? (prev["cwd"] as? String) ?? FileManager.default.currentDirectoryPath
    let stamp = isoTimestampNow()
    var status = prev["status"] as? String ?? "ready"
    var prompt = prev["prompt"] as? String
    var tool = prev["tool"] as? String
    let msg = String(((input["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))

    switch event {
    case "SessionStart":
        status = "ready"; tool = nil
    case "BeforeAgent":
        status = "working"; tool = nil
        if let p = ((input["prompt"] as? String) ?? (input["user_prompt"] as? String)).flatMap({ flattenSingleLine($0) }) {
            prompt = p
        }
    case "AfterTool":
        status = "working"
        let tName = (input["tool_name"] as? String) ?? (input["toolName"] as? String) ?? ""
        if !tName.isEmpty {
            let ti = (input["tool_input"] as? [String: Any]) ?? (input["toolInput"] as? [String: Any]) ?? [:]
            tool = describeToolCall(name: tName, args: ti)
        }
    case "Notification":
        let ntype = ((input["notification_type"] as? String) ?? (input["type"] as? String) ?? "").lowercased()
        let idle = msg.lowercased().contains("waiting for your input") || ntype == "idle"
        if !idle { status = "blocked" }
    case "AfterAgent":
        status = "done"; tool = nil
    default:
        break
    }

    var record: [String: Any] = [
        "sessionId": sessionId,
        "kind": "cli",
        "status": status,
        "project": (cwd as NSString).lastPathComponent.isEmpty ? "Gemini CLI" : (cwd as NSString).lastPathComponent,
        "cwd": cwd,
        "startedAt": prev["startedAt"] as? String ?? stamp,
        "updatedAt": stamp,
        "pid": callerProcessPid(),
    ]
    if let prompt, !prompt.isEmpty { record["prompt"] = prompt }
    if let tool, !tool.isEmpty { record["tool"] = tool }
    if let tp = (input["transcript_path"] as? String) ?? (prev["transcriptPath"] as? String), !tp.isEmpty {
        record["transcriptPath"] = tp
    }
    if let approved = prev["approvedRules"] as? [String], !approved.isEmpty {
        record["approvedRules"] = approved
    }
    if status == "blocked" {
        let m = msg.isEmpty ? (prev["message"] as? String ?? "") : msg
        if !m.isEmpty { record["message"] = m }
    }
    writeAtomicJSON(record, to: file)
    emit([:])
    exit(0)
}

if let i = args.firstIndex(of: "--hook") {
    let state = args.count > i + 1 ? args[i + 1] : "running"
    var input: [String: Any] = [:]
    if isatty(fileno(stdin)) == 0 {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        input = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    var msg: [String: Any] = ["kind": "claude", "source": "code", "state": state]
    let project = (input["cwd"] as? String).map { ($0 as NSString).lastPathComponent }
    if let p = input["prompt"] as? String {
        msg["title"] = "Claude Code" + (project.map { " · \($0)" } ?? "")
        msg["detail"] = String(p.prefix(80))
    } else if let m = input["message"] as? String {
        msg["detail"] = m
    }
    if state == "done" { msg["title"] = "Claude Code ist fertig" + (project.map { " · \($0)" } ?? "") }
    post(msg)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    exit(0)
}

if let i = args.firstIndex(of: "--send"), args.count > i + 1,
   let d = try? JSONSerialization.jsonObject(with: Data(args[i + 1].utf8)) as? [String: Any] {
    post(d)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    exit(0)
}

// MARK: MCP-Server (JSON-RPC über stdio)

let tools: [[String: Any]] = [
    [
        "name": "notch_status",
        "description": "Zeigt den Fortschritt einer Aufgabe live in der Notch (Dynamic Island) auf dem Mac des Nutzers. Bei größeren, mehrstufigen Aufträgen: zu Beginn state=running mit kurzem title und dem geplanten Ablauf als steps (Liste kurzer Schritt-Namen) senden; bei jedem neuen Schritt step (1-basiert) und detail (was gerade passiert) aktualisieren, optional progress (0–1); am Ende state=done mit einem kurzen detail zum Ergebnis (oder state=error). state=waiting, wenn eine Rückfrage an den Nutzer offen ist. Shows live task progress (with step list) in the Mac's notch island.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "state": ["type": "string", "enum": ["running", "waiting", "done", "error"], "description": "Status der Aufgabe"],
                "title": ["type": "string", "description": "Kurzer Titel, z. B. „Recherche Mietrecht“"],
                "detail": ["type": "string", "description": "Aktueller Schritt, z. B. „Lese Quelle 3 von 8“"],
                "progress": ["type": "number", "minimum": 0, "maximum": 1, "description": "Fortschritt von 0 bis 1 (optional)"],
                "steps": ["type": "array", "items": ["type": "string"], "description": "Geplante Schritte, z. B. [\"Quellen suchen\", \"Lesen\", \"Bericht schreiben\"] (einmal zu Beginn)"],
                "step": ["type": "integer", "minimum": 1, "description": "Aktueller Schritt (1-basiert)"],
            ],
            "required": ["state"],
        ],
    ],
    [
        "name": "notch_toast",
        "description": "Zeigt eine kurze Mitteilung in der Notch des Macs (z. B. Erinnerung oder Ergebnis).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "title": ["type": "string"],
                "subtitle": ["type": "string"],
                "icon": ["type": "string", "description": "Optional: Name eines SF Symbols, z. B. bell.fill"],
            ],
            "required": ["title"],
        ],
    ],
    [
        "name": "notch_timer",
        "description": "Startet einen Timer in der Notch des Macs.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "minutes": ["type": "number", "description": "Dauer in Minuten (Dezimalzahl möglich)"],
                "label": ["type": "string", "description": "Optionale Bezeichnung"],
            ],
            "required": ["minutes"],
        ],
    ],
]

func send(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

func reply(_ id: Any, _ result: [String: Any]) {
    send(["jsonrpc": "2.0", "id": id, "result": result])
}

func text(_ s: String, error: Bool = false) -> [String: Any] {
    ["content": [["type": "text", "text": s]], "isError": error]
}

let mcpIsGemini: Bool = {
    if let i = args.firstIndex(of: "--provider"), args.count > i + 1, args[i + 1].lowercased() == "gemini" {
        return true
    }
    let env = ProcessInfo.processInfo.environment
    return env["ANTIGRAVITY_AGENT"] != nil || env["ANTIGRAVITY_CONVERSATION_ID"] != nil || env["GEMINI_CLI"] != nil
}()

while let line = readLine(strippingNewline: true) {
    guard let data = line.data(using: .utf8),
          let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
    let method = msg["method"] as? String ?? ""
    let params = msg["params"] as? [String: Any] ?? [:]
    guard let id = msg["id"] else { continue } // Benachrichtigungen ignorieren

    switch method {
    case "initialize":
        reply(id, [
            "protocolVersion": params["protocolVersion"] as? String ?? "2024-11-05",
            "capabilities": ["tools": [String: Any]()],
            "serverInfo": ["name": "notch-island", "version": "1.0.0"],
        ])
    case "ping":
        reply(id, [:])
    case "tools/list":
        reply(id, ["tools": tools])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        var a = params["arguments"] as? [String: Any] ?? [:]
        switch name {
        case "notch_status":
            a["kind"] = mcpIsGemini ? "gemini" : "claude"
            a["source"] = "mcp"
            post(a)
            reply(id, text("Notch aktualisiert (\(a["state"] as? String ?? "running"))."))
        case "notch_toast":
            a["kind"] = "toast"
            if mcpIsGemini { a["provider"] = "gemini" }
            post(a)
            reply(id, text("Mitteilung angezeigt."))
        case "notch_timer":
            a["kind"] = "timer"
            post(a)
            reply(id, text("Timer gestartet."))
        default:
            reply(id, text("Unbekanntes Werkzeug: \(name)", error: true))
        }
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
    }
}
