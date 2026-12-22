import XCTest
import Foundation
@testable import NotchIsland

final class ClaudeSyncTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchIslandTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - 1. SessionRegistry

    func testRegistryFiltersSparesDaemonsAndSdkCliAndPicksLiveNewest() throws {
        let regDir = tempDir.appendingPathComponent("reg")
        try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)

        func writeEntry(_ file: String, _ dict: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: dict)
            try data.write(to: regDir.appendingPathComponent(file))
        }

        let myPid = Int(ProcessInfo.processInfo.processIdentifier)

        // 1) Unclaimed spare background worker -> must be ignored
        try writeEntry("1001.json", [
            "pid": myPid,
            "sessionId": "spare-session",
            "kind": "bg",
            "spare": true,
            "startedAt": 1_700_000_000_000.0,
        ])

        // 2) Helper process via isHelper -> must be ignored
        try writeEntry("1002.json", [
            "pid": 424242,
            "sessionId": "helper-session",
            "kind": "bg",
            "startedAt": 1_700_000_000_000.0,
        ])

        // 3) Dead older PID vs live newer PID for same sessionId -> live wins, fields parsed
        try writeEntry("1003.json", [
            "pid": 999_998,
            "sessionId": "live-session",
            "name": "Old Dead",
            "kind": "interactive",
            "entrypoint": "cli",
            "cwd": "/Users/test/Project",
            "startedAt": 1_700_000_000_000.0,
        ])
        try writeEntry("1004.json", [
            "pid": myPid,
            "sessionId": "live-session",
            "name": "Semester-Planer iOS",
            "kind": "interactive",
            "entrypoint": "claude-desktop",
            "cwd": "/Users/test/SemesterPlaner/",
            "startedAt": 1_700_000_010_000,
            "status": "waiting",
            "waitingFor": "permission prompt",
            "statusUpdatedAt": 1_700_000_025_500,
        ])

        let loaded = SessionRegistry.load(directory: regDir, isHelper: { $0 == 424242 })
        XCTAssertNil(loaded["spare-session"])
        XCTAssertNil(loaded["helper-session"])

        let entry = try XCTUnwrap(loaded["live-session"])
        XCTAssertEqual(entry.pid, myPid)
        XCTAssertEqual(entry.name, "Semester-Planer iOS")
        XCTAssertEqual(entry.entrypoint, "claude-desktop")
        XCTAssertEqual(entry.project, "SemesterPlaner")
        XCTAssertEqual(entry.status, "waiting")
        XCTAssertEqual(entry.waitingFor, "permission prompt")
        XCTAssertEqual(entry.statusUpdatedAt, 1_700_000_025_500)
        XCTAssertTrue(entry.isRealTerminal)
        XCTAssertTrue(entry.isInteractive)

        var sdkEntry = entry
        sdkEntry.entrypoint = "sdk-cli"
        XCTAssertFalse(sdkEntry.isRealTerminal)

        var daemonEntry = entry
        daemonEntry.kind = "daemon-worker"
        XCTAssertFalse(daemonEntry.isRealTerminal)
    }

    // MARK: - 2. SessionLoader Reconciliation, Healing, Pruning & Sorting

    func testDateCodingSupportsBothFractionalAndLegacyISO8601() throws {
        let legacyJSON = """
        {
          "sessionId": "s1",
          "status": "done",
          "project": "Demo",
          "cwd": "/tmp/demo",
          "startedAt": "2026-12-07T12:57:40Z",
          "updatedAt": "2026-12-07T12:58:50Z"
        }
        """.data(using: .utf8)!

        let fractionalJSON = """
        {
          "sessionId": "s2",
          "status": "working",
          "project": "Demo",
          "cwd": "/tmp/demo",
          "prompt": "Build & test everything",
          "startedAt": "2026-12-07T12:57:40.125Z",
          "updatedAt": "2026-12-07T12:58:50.875Z"
        }
        """.data(using: .utf8)!

        let decoder = SessionCoding.decoder()
        let s1 = try decoder.decode(ClaudeSession.self, from: legacyJSON)
        let s2 = try decoder.decode(ClaudeSession.self, from: fractionalJSON)
        XCTAssertEqual(s1.status, .done)
        XCTAssertEqual(s2.prompt, "Build & test everything")
        XCTAssertGreaterThan(s2.updatedAt, s1.updatedAt)
    }

    func testReconcileHealsInterruptedWorkingSessionButPreservesNormalDoneAndStopFailure() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)

        // Case A: User hit Esc 0.4s after submitting prompt -> Stop never fired, registry went "idle"
        let stuckWorking = ClaudeSession(
            sessionId: "esc-session",
            status: .working,
            project: "App",
            cwd: "/tmp/app",
            startedAt: t0,
            updatedAt: t0,
            subagents: 2
        )
        let idleEntry = RegistryEntry(
            sessionId: "esc-session",
            pid: 100,
            kind: "interactive",
            entrypoint: "cli",
            cwd: "/tmp/app",
            startedAt: t0.timeIntervalSince1970 * 1000,
            status: "idle",
            statusUpdatedAt: (t0.timeIntervalSince1970 + 0.4) * 1000
        )
        let healedEsc = SessionLoader.reconcile(stuckWorking, with: idleEntry, now: t0.addingTimeInterval(1.2))
        XCTAssertEqual(healedEsc.status, .ready, "Interrupted working session must heal to .ready")
        XCTAssertEqual(healedEsc.subagents, 0)

        // Case B: Normal turn finished via Stop (.done) -> registry going "idle" 30ms later MUST keep .done (green!)
        let normalDone = ClaudeSession(
            sessionId: "done-session",
            status: .done,
            project: "App",
            cwd: "/tmp/app",
            startedAt: t0,
            updatedAt: t0.addingTimeInterval(10)
        )
        var doneEntry = idleEntry
        doneEntry.sessionId = "done-session"
        doneEntry.statusUpdatedAt = (t0.timeIntervalSince1970 + 10.03) * 1000
        let keptDone = SessionLoader.reconcile(normalDone, with: doneEntry, now: t0.addingTimeInterval(15))
        XCTAssertEqual(keptDone.status, .done, "Finished turn must remain green (.done)")

        // Case C: StopFailure (.blocked with rate_limit) -> registry goes "idle" 40ms later -> MUST stay .blocked
        let stopFailed = ClaudeSession(
            sessionId: "fail-session",
            status: .blocked,
            project: "App",
            cwd: "/tmp/app",
            message: "rate_limit",
            startedAt: t0,
            updatedAt: t0.addingTimeInterval(20)
        )
        var failEntry = idleEntry
        failEntry.sessionId = "fail-session"
        failEntry.statusUpdatedAt = (t0.timeIntervalSince1970 + 20.04) * 1000
        let keptFailed = SessionLoader.reconcile(stopFailed, with: failEntry, now: t0.addingTimeInterval(30))
        XCTAssertEqual(keptFailed.status, .blocked, "StopFailure alert must not be wiped by immediate idle transition")
        XCTAssertEqual(keptFailed.message, "rate_limit")

        // Case D: Terminal permission prompt was open (.blocked), user pressed Esc 3s later -> heals to .ready
        var cancelledPromptEntry = idleEntry
        cancelledPromptEntry.sessionId = "fail-session"
        cancelledPromptEntry.statusUpdatedAt = (t0.timeIntervalSince1970 + 23.5) * 1000
        let healedCancel = SessionLoader.reconcile(stopFailed, with: cancelledPromptEntry, now: t0.addingTimeInterval(25))
        XCTAssertEqual(healedCancel.status, .ready, "Interactive prompt cancelled via Esc after >1s must clear red dot")
        XCTAssertNil(healedCancel.message)
    }

    func testReconcileDetectsTerminalWaitingAndHealsOnBusy() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_500)
        let working = ClaudeSession(
            sessionId: "plan-session",
            status: .working,
            project: "App",
            cwd: "/tmp/app",
            startedAt: t0,
            updatedAt: t0
        )

        // ExitPlanMode or "In Terminal" handoff: Claude Code sets status="waiting", waitingFor="permission prompt"
        let waitingEntry = RegistryEntry(
            sessionId: "plan-session",
            pid: 200,
            kind: "interactive",
            entrypoint: "cli",
            cwd: "/tmp/app",
            startedAt: t0.timeIntervalSince1970 * 1000,
            status: "waiting",
            waitingFor: "permission prompt",
            statusUpdatedAt: (t0.timeIntervalSince1970 + 5) * 1000
        )
        let blocked = SessionLoader.reconcile(working, with: waitingEntry, now: t0.addingTimeInterval(6))
        XCTAssertEqual(blocked.status, .blocked)
        XCTAssertNotNil(blocked.message)

        // User approves in terminal -> Claude Code flips status="busy"
        var busyEntry = waitingEntry
        busyEntry.status = "busy"
        busyEntry.waitingFor = nil
        busyEntry.statusUpdatedAt = (t0.timeIntervalSince1970 + 8) * 1000
        let resumed = SessionLoader.reconcile(blocked, with: busyEntry, now: t0.addingTimeInterval(8.2))
        XCTAssertEqual(resumed.status, .working)
        XCTAssertNil(resumed.message)
    }

    func testLoadPrunesDeadFilesAndIncludesPreExistingActiveInteractiveSessions() throws {
        let sdir = tempDir.appendingPathComponent("notch-sessions")
        try FileManager.default.createDirectory(at: sdir, withIntermediateDirectories: true)

        let t0 = Date(timeIntervalSince1970: 1_700_001_000)
        let deadSession = ClaudeSession(
            sessionId: "dead-1",
            status: .working,
            project: "Old",
            cwd: "/tmp/old",
            startedAt: t0,
            updatedAt: t0
        )
        try SessionCoding.encoder().encode(deadSession)
            .write(to: sdir.appendingPathComponent("dead-1.json"))

        let registry: [String: RegistryEntry] = [
            // Interactive session started BEFORE hooks were installed, currently busy -> must show up!
            "prehook-busy": RegistryEntry(
                sessionId: "prehook-busy",
                pid: 501,
                name: "Pre-Hook Active",
                kind: "interactive",
                entrypoint: "cli",
                cwd: "/tmp/prehook",
                startedAt: t0.timeIntervalSince1970 * 1000,
                status: "busy",
                statusUpdatedAt: t0.timeIntervalSince1970 * 1000
            ),
            // Forgotten idle interactive tab that never fired a hook -> stays hidden
            "forgotten-idle": RegistryEntry(
                sessionId: "forgotten-idle",
                pid: 502,
                kind: "interactive",
                entrypoint: "cli",
                cwd: "/tmp/idle",
                startedAt: t0.timeIntervalSince1970 * 1000,
                status: "idle",
                statusUpdatedAt: t0.timeIntervalSince1970 * 1000
            ),
        ]

        let sessions = SessionLoader.load(
            directory: sdir,
            registry: registry,
            now: t0.addingTimeInterval(5),
            pruneStaleFiles: true,
            isAlive: { $0 == 501 || $0 == 502 }
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: sdir.appendingPathComponent("dead-1.json").path),
                       "Dead session file must be pruned")
        XCTAssertEqual(sessions.map(\.sessionId), ["prehook-busy"])
        XCTAssertEqual(sessions.first?.status, .working)
    }

    func testSortingUsesDisplayStatusSoExpiredDoneDoesNotBuryActiveWorkingSessions() {
        let now = Date(timeIntervalSince1970: 1_700_010_000)
        // Old done session (finished 2 hours ago -> displayStatus is .ready / grey!)
        let oldDone = ClaudeSession(
            sessionId: "old-done",
            status: .done,
            project: "Old",
            cwd: "/tmp/old",
            startedAt: now.addingTimeInterval(-7200),
            updatedAt: now.addingTimeInterval(-7000)
        )
        // Actively working session started more recently -> yellow!
        let activeWorking = ClaudeSession(
            sessionId: "active-work",
            status: .working,
            project: "Active",
            cwd: "/tmp/active",
            startedAt: now.addingTimeInterval(-60),
            updatedAt: now.addingTimeInterval(-10)
        )
        // Fresh unacknowledged done session (finished 10s ago -> green!)
        let freshDone = ClaudeSession(
            sessionId: "fresh-done",
            status: .done,
            project: "Fresh",
            cwd: "/tmp/fresh",
            startedAt: now.addingTimeInterval(-120),
            updatedAt: now.addingTimeInterval(-10)
        )

        let store = SessionStore(
            directory: tempDir.appendingPathComponent("s"),
            registryDirectory: tempDir.appendingPathComponent("r")
        )
        let sorted = SessionLoader.sort([oldDone, activeWorking, freshDone]) {
            store.displayStatus($0, now: now)
        }
        XCTAssertEqual(sorted.map(\.sessionId), ["fresh-done", "active-work", "old-done"],
                       "Expired grey .done session must sort after green and yellow sessions")
    }

    // MARK: - 3. TranscriptReader (Large turns, last-prompt, toolUseResult filtering, custom-title)

    func testTranscriptReaderHandlesLastPromptToolResultsAndHugeSingleTurns() throws {
        let projDir = tempDir.appendingPathComponent("projects/-Users-test-App")
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        // 1) Transcript with Claude Code 2.1+ `last-prompt`, `custom-title`, and a `user` toolUseResult carrying text
        let s1URL = projDir.appendingPathComponent("sess-1.jsonl")
        let s1Lines: [[String: Any]] = [
            ["type": "user", "timestamp": "2026-12-07T12:00:00.000Z", "message": ["content": "Initial prompt"]],
            ["type": "assistant", "timestamp": "2026-12-07T12:00:05.000Z", "message": [
                "content": [["type": "tool_use", "name": "Bash", "input": ["command": "swift test"]]]
            ]],
            // A tool result wrapped in type="user" with extra text attachment MUST NOT overwrite prompt or reset tool!
            ["type": "user", "timestamp": "2026-12-07T12:00:08.000Z", "toolUseResult": ["exitCode": 0], "message": [
                "content": [["type": "text", "text": "Hook context after tool result"]]
            ]],
            ["type": "last-prompt", "lastPrompt": "Ensure Claude Code sync is seamless", "sessionId": "sess-1"],
            ["type": "custom-title", "customTitle": "Notch Island Sync Audit", "sessionId": "sess-1"],
        ]
        let s1Text = try s1Lines
            .map { String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }
            .joined(separator: "\n") + "\n"
        try s1Text.write(to: s1URL, atomically: true, encoding: .utf8)

        // 2) Huge single-turn transcript where the tail window only sees giant api-request-blobs (> tailBytes)
        let s2URL = projDir.appendingPathComponent("sess-huge.jsonl")
        let headLine = try JSONSerialization.data(withJSONObject: [
            "type": "user",
            "timestamp": "2026-12-07T12:10:00.000Z",
            "message": ["content": "Refactor huge iOS view hierarchy"],
        ])
        let fillerBlob = String(repeating: "x", count: 8_000)
        var hugeChunk = String(data: headLine, encoding: .utf8)! + "\n"
        for i in 0..<6 {
            let blob = try JSONSerialization.data(withJSONObject: [
                "type": "api-request-blob",
                "timestamp": "2026-12-07T12:10:0\(i).500Z",
                "payload": fillerBlob,
            ])
            hugeChunk += String(data: blob, encoding: .utf8)! + "\n"
        }
        try hugeChunk.write(to: s2URL, atomically: true, encoding: .utf8)

        let reader = TranscriptReader(
            projectsDirectory: tempDir.appendingPathComponent("projects"),
            tailBytes: 16 * 1024,
            headBytes: 8 * 1024
        )

        XCTAssertEqual(reader.lastPrompt(for: "sess-1"), "Ensure Claude Code sync is seamless")
        XCTAssertEqual(reader.customTitle(for: "sess-1"), "Notch Island Sync Audit")
        XCTAssertEqual(reader.lastTool(for: "sess-1"), "Bash · swift test",
                       "toolUseResult user entry must not hide the active turn's lastTool")
        XCTAssertNotNil(reader.lastActivity(for: "sess-1"))

        XCTAssertEqual(reader.lastPrompt(for: "sess-huge"), "Refactor huge iOS view hierarchy",
                       "Head fallback must recover the prompt when a single turn exceeds tailBytes")
    }

    // MARK: - 4. End-to-End notch-mcp Hook CLI & ClaudeCodeBridge Tests

    private func notchMCPURL() throws -> URL {
        // Locate built `notch-mcp` next to test bundle in `.build/...`
        var dir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        for _ in 0..<4 {
            let candidate = dir.appendingPathComponent("notch-mcp")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            dir.deleteLastPathComponent()
        }
        throw XCTSkip("notch-mcp binary not found in build products directory")
    }

    func testNotchMCPInstallAndFullHookStateMachine() throws {
        let mcp = try notchMCPURL()
        let sessionsDir = tempDir.appendingPathComponent("hook-sessions")
        let settingsFile = tempDir.appendingPathComponent("settings.json")

        // Pre-populate settings.json with a legacy `PreToolUse` Agent|Task notch-mcp hook + a custom user hook
        let initialSettings: [String: Any] = [
            "model": "claude-opus-5-5",
            "hooks": [
                "PreToolUse": [
                    ["matcher": "Agent|Task", "hooks": [["type": "command", "command": "/old/notch-mcp --hook session SubagentStart"]]],
                    ["matcher": "Bash", "hooks": [["type": "command", "command": "echo custom-user-hook"]]],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: initialSettings).write(to: settingsFile)

        @discardableResult
        func runMCP(_ args: [String], stdin: [String: Any]? = nil) throws -> String {
            let p = Process()
            p.executableURL = mcp
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["NOTCH_SESSIONS_DIR"] = sessionsDir.path
            env["NOTCH_CLAUDE_SETTINGS"] = settingsFile.path
            p.environment = env
            let outPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = Pipe()
            if let stdin {
                let inPipe = Pipe()
                p.standardInput = inPipe
                try p.run()
                inPipe.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: stdin))
                try inPipe.fileHandleForWriting.close()
            } else {
                try p.run()
            }
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
            return String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }

        // 1) Test --install-claude-code migration
        try runMCP(["--install-claude-code"])
        let installed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: settingsFile)) as? [String: Any]
        )
        let hooks = try XCTUnwrap(installed["hooks"] as? [String: Any])
        for expected in ["PermissionRequest", "PreToolUse", "SessionStart", "UserPromptSubmit",
                         "Notification", "Stop", "StopFailure", "SessionEnd", "SubagentStart", "SubagentStop"] {
            XCTAssertNotNil(hooks[expected], "Missing hook event \(expected)")
        }
        let preToolGroups = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertTrue(preToolGroups.contains { ($0["matcher"] as? String) == "Bash" }, "Custom user hook must stay intact")
        XCTAssertFalse(preToolGroups.contains { ($0["matcher"] as? String) == "Agent|Task" }, "Legacy PreToolUse Agent|Task must be migrated to native SubagentStart")

        func readSession(_ id: String = "sid-1") throws -> ClaudeSession? {
            let url = sessionsDir.appendingPathComponent("\(id).json")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try SessionCoding.decoder().decode(ClaudeSession.self, from: Data(contentsOf: url))
        }

        // 2) SessionStart -> UserPromptSubmit (captures prompt!) -> SubagentStart -> Stop -> SubagentStop
        try runMCP(["--hook", "session", "SessionStart"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland"])
        XCTAssertEqual(try readSession()?.status, .ready)

        try runMCP(["--hook", "session", "UserPromptSubmit"], stdin: [
            "session_id": "sid-1",
            "cwd": "/tmp/NotchIsland",
            "prompt": "Test   alles\nund halte Sessions synchron!",
        ])
        var s = try XCTUnwrap(readSession())
        XCTAssertEqual(s.status, .working)
        XCTAssertEqual(s.prompt, "Test alles und halte Sessions synchron!")

        try runMCP(["--hook", "session", "SubagentStart"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland"])
        s = try XCTUnwrap(readSession())
        XCTAssertEqual(s.status, .working)
        XCTAssertEqual(s.subagents, 1)
        XCTAssertEqual(s.prompt, "Test alles und halte Sessions synchron!", "Prompt must persist across subsequent hook events")

        // Main stops while subagent is still running -> stays working!
        try runMCP(["--hook", "session", "Stop"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland"])
        XCTAssertEqual(try readSession()?.status, .working)

        // Subagent finishes -> now done!
        try runMCP(["--hook", "session", "SubagentStop"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland"])
        XCTAssertEqual(try readSession()?.status, .done)

        // 3) Notification types: agent_completed & idle_prompt must NOT turn done into blocked!
        try runMCP(["--hook", "session", "Notification"], stdin: [
            "session_id": "sid-1",
            "cwd": "/tmp/NotchIsland",
            "notification_type": "agent_completed",
            "message": "Task finished",
        ])
        XCTAssertEqual(try readSession()?.status, .done, "agent_completed notification must not flip done to blocked")

        try runMCP(["--hook", "session", "Notification"], stdin: [
            "session_id": "sid-1",
            "cwd": "/tmp/NotchIsland",
            "notification_type": "permission_prompt",
            "message": "Claude needs permission for Bash",
        ])
        s = try XCTUnwrap(readSession())
        XCTAssertEqual(s.status, .blocked)
        XCTAssertEqual(s.message, "Claude needs permission for Bash")

        // Elicitation response heals blocked -> working when main not stopped
        try runMCP(["--hook", "session", "UserPromptSubmit"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland", "prompt": "Next"])
        try runMCP(["--hook", "session", "Notification"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland", "notification_type": "agent_needs_input", "message": "Pick option"])
        XCTAssertEqual(try readSession()?.status, .blocked)
        try runMCP(["--hook", "session", "Notification"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland", "notification_type": "elicitation_complete"])
        XCTAssertEqual(try readSession()?.status, .working)

        // 4) StopFailure marks session blocked with error reason & resets subagents
        try runMCP(["--hook", "session", "SubagentStart"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland"])
        try runMCP(["--hook", "session", "StopFailure"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland", "error": "rate_limit_error"])
        s = try XCTUnwrap(readSession())
        XCTAssertEqual(s.status, .blocked)
        XCTAssertEqual(s.subagents, 0)
        XCTAssertEqual(s.message, "rate_limit_error")

        // 5) SessionEnd removes file
        try runMCP(["--hook", "session", "SessionEnd"], stdin: ["session_id": "sid-1", "cwd": "/tmp/NotchIsland"])
        XCTAssertNil(try readSession())
    }

    func testClaudeCodeBridgeMultiPromptQueueAndQuestionAnswers() throws {
        let oldDir = HookChannel.dir
        let customHookDir = tempDir.appendingPathComponent("hook-channel")
        try FileManager.default.createDirectory(at: customHookDir, withIntermediateDirectories: true)
        HookChannel.dir = customHookDir
        defer { HookChannel.dir = oldDir }

        let claude = ClaudeService.shared
        let id1 = UUID().uuidString
        let id2 = UUID().uuidString
        let req1URL = HookChannel.dir.appendingPathComponent("req-\(id1).json")
        let req2URL = HookChannel.dir.appendingPathComponent("req-\(id2).json")
        let seen1URL = HookChannel.dir.appendingPathComponent("seen-\(id1)")
        let seen2URL = HookChannel.dir.appendingPathComponent("seen-\(id2)")
        let ans1URL = HookChannel.dir.appendingPathComponent("ans-\(id1)")
        let ans2URL = HookChannel.dir.appendingPathComponent("ans-\(id2)")
        defer {
            for u in [req1URL, req2URL, seen1URL, seen2URL, ans1URL, ans2URL] {
                try? FileManager.default.removeItem(at: u)
            }
            claude.dropExternal(id1)
            claude.dropExternal(id2)
        }

        let myPid = Int(ProcessInfo.processInfo.processIdentifier)
        try JSONSerialization.data(withJSONObject: [
            "pid": myPid,
            "tool": "Bash",
            "detail": "npm test",
            "description": "Run test suite",
            "sessionId": "sess-a",
            "cwd": "/tmp/proj-a",
            "suggestions": [["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "npm test:*"]]]],
        ]).write(to: req1URL)

        try JSONSerialization.data(withJSONObject: [
            "pid": myPid,
            "sessionId": "sess-b",
            "cwd": "/tmp/proj-b",
            "questions": [
                [
                    "question": "Which target?",
                    "header": "Target",
                    "multiSelect": false,
                    "options": [["label": "macOS", "description": "AppKit"], ["label": "iOS", "description": "SwiftUI"]],
                ],
                [
                    "question": "Extra notes?",
                    "header": "Notes",
                    "multiSelect": false,
                    "options": [["label": "None", "description": ""]],
                ],
            ],
        ]).write(to: req2URL)

        claude.addCodeRequest(id: id1, kind: .permission)
        claude.addCodeRequest(id: id2, kind: .question)

        XCTAssertTrue(FileManager.default.fileExists(atPath: seen1URL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: seen2URL.path))
        XCTAssertEqual(claude.pendingSessions, Set(["sess-a", "sess-b"]))
        XCTAssertEqual(claude.queueCount, 2)
        XCTAssertEqual(claude.permission?.key, "ext|" + id1)

        // Cycle to second open prompt (sess-b question) via cyclePrompt()
        claude.cyclePrompt()
        XCTAssertEqual(claude.permission?.key, "ext|" + id2)

        // Answer question 1 via option click, question 2 via free-text
        let q1Opt = try XCTUnwrap(claude.permission?.options.first { $0.label == "macOS" })
        claude.respond(q1Opt)
        XCTAssertEqual(claude.permission?.key, "ext|" + id2, "Must advance to page 2 of multi-question request")
        claude.respondText("Ship universal binary")

        let ans2Data = try Data(contentsOf: ans2URL)
        let ans2Obj = try XCTUnwrap(JSONSerialization.jsonObject(with: ans2Data) as? [String: Any])
        let answers = try XCTUnwrap(ans2Obj["answers"] as? [String: String])
        XCTAssertEqual(answers["Which target?"], "macOS")
        XCTAssertEqual(answers["Extra notes?"], "Ship universal binary")

        // Automatically falls back to remaining open prompt (id1)!
        XCTAssertEqual(claude.permission?.key, "ext|" + id1)
        XCTAssertEqual(claude.pendingSessions, Set(["sess-a"]))

        let alwaysOpt = try XCTUnwrap(claude.permission?.options.first { $0.role == .always })
        claude.respond(alwaysOpt)
        let ans1Str = String(data: try Data(contentsOf: ans1URL), encoding: .utf8)
        XCTAssertEqual(ans1Str, "always")
        XCTAssertTrue(claude.pendingSessions.isEmpty)
        XCTAssertNil(claude.permission)
    }

    func testLiveNotchMCPPermissionAndQuestionSubprocessHandshake() throws {
        let mcp = try notchMCPURL()
        let oldDir = HookChannel.dir
        let customHookDir = tempDir.appendingPathComponent("live-ipc")
        try FileManager.default.createDirectory(at: customHookDir, withIntermediateDirectories: true)
        HookChannel.dir = customHookDir
        defer { HookChannel.dir = oldDir }

        let claude = ClaudeService.shared

        // Spawn `notch-mcp --hook permission` as a real child process
        let p = Process()
        p.executableURL = mcp
        p.arguments = ["--hook", "permission"]
        var env = ProcessInfo.processInfo.environment
        env["NOTCH_HOOK_DIR"] = customHookDir.path
        p.environment = env
        let inPipe = Pipe()
        let outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = Pipe()
        try p.run()

        let inputPayload: [String: Any] = [
            "tool_name": "Bash",
            "tool_input": ["command": "git status", "description": "Check repo status"],
            "session_id": "live-ipc-sess",
            "cwd": "/tmp/notch-island",
            "permission_suggestions": [
                ["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "git status"]]],
                // bypassPermissions must be stripped for safety!
                ["type": "setMode", "mode": "bypassPermissions"],
            ],
        ]
        inPipe.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: inputPayload))
        try inPipe.fileHandleForWriting.close()

        // Wait up to 2s for `req-<id>.json` to appear in customHookDir
        var reqId: String?
        let deadline = Date().addingTimeInterval(2.0)
        while reqId == nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let files = (try? FileManager.default.contentsOfDirectory(atPath: customHookDir.path)) ?? []
            if let f = files.first(where: { $0.hasPrefix("req-") && $0.hasSuffix(".json") }) {
                reqId = String(f.dropFirst(4).dropLast(5))
            }
        }
        let id = try XCTUnwrap(reqId, "notch-mcp must write req-<id>.json")

        // Bridge picks up the request, writes seen-<id>, and answers "Immer erlauben"
        claude.addCodeRequest(id: id, kind: .permission)
        let alwaysOpt = try XCTUnwrap(claude.permission?.options.first { $0.role == .always })
        claude.respond(alwaysOpt)

        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: stdoutData) as? [String: Any])
        let hookOut = try XCTUnwrap(outJSON["hookSpecificOutput"] as? [String: Any])
        XCTAssertEqual(hookOut["hookEventName"] as? String, "PermissionRequest")
        let decision = try XCTUnwrap(hookOut["decision"] as? [String: Any])
        XCTAssertEqual(decision["behavior"] as? String, "allow")
        let updatedPerms = try XCTUnwrap(decision["updatedPermissions"] as? [[String: Any]])
        XCTAssertEqual(updatedPerms.count, 1, "bypassPermissions must be filtered out, addRules preserved")
    }

    func testStandaloneClaudeDesktopTaskVisibilityAndImmediateForegroundTab() {
        let now = Date()
        let desktopTask = ClaudeTask(source: .desktop, title: "Claude Desktop Chat", state: .running, startedAt: now)
        XCTAssertTrue(desktopTask.isBig, "Running Claude Desktop task must immediately qualify as primary (no 45s delay)")

        // 1) Two idle Claude Code sessions in SessionStore + running Claude Desktop task -> MUST show standalone card!
        var idleDesktopCode = ClaudeSession(
            sessionId: "idle-code-1",
            status: .done,
            project: "SemesterPlaner",
            cwd: "/tmp/sp",
            startedAt: now.addingTimeInterval(-3600),
            updatedAt: now.addingTimeInterval(-3000)
        )
        idleDesktopCode.entrypoint = "claude-desktop"
        XCTAssertTrue(
            ClaudeService.hasStandaloneTask(current: desktopTask, codeSessions: [idleDesktopCode], displayStatus: { _ in .ready }),
            "Running Claude Desktop chat must NOT be hidden by idle Claude Code sessions"
        )

        // 2) Active Claude Code session INSIDE Claude Desktop -> already represented in SessionsPanel -> no duplicate banner
        var activeDesktopCode = idleDesktopCode
        activeDesktopCode.status = .working
        XCTAssertFalse(
            ClaudeService.hasStandaloneTask(current: desktopTask, codeSessions: [activeDesktopCode], displayStatus: { $0.status }),
            "Active claude-desktop Code session already represents this run in SessionsPanel"
        )

        // 3) Active Claude Code session in Terminal (`cli`) + simultaneous Claude Desktop chat -> MUST show BOTH!
        var activeTerminalCode = activeDesktopCode
        activeTerminalCode.entrypoint = "cli"
        XCTAssertTrue(
            ClaudeService.hasStandaloneTask(current: desktopTask, codeSessions: [activeTerminalCode], displayStatus: { $0.status }),
            "Terminal Claude Code session must not hide a simultaneous Claude Desktop chat"
        )

        // 4) Foreground tab: while Claude Desktop is running (even 0s after start), defaultTab() must select `.claude`
        let claude = ClaudeService.shared
        let model = IslandModel.shared
        let savedPrimary = UserDefaults.standard.string(forKey: Prefs.claudePrimary)
        let savedHidden = model.hiddenTabs
        defer {
            claude.finish(.done, silent: true)
            if let savedPrimary { UserDefaults.standard.set(savedPrimary, forKey: Prefs.claudePrimary) }
            else { UserDefaults.standard.removeObject(forKey: Prefs.claudePrimary) }
            model.hiddenTabs = savedHidden
            model.collapse()
        }
        model.hiddenTabs.remove(.claude)
        claude.primaryMode = .auto
        claude.handleExternal(["source": "desktop", "state": "running", "title": "Live Desktop Chat"])
        XCTAssertTrue(claude.isPrimary)
        XCTAssertEqual(model.defaultTab(), .claude, "Opening island while Claude is running must bring Claude tab to foreground")
    }

    func testClaudeDesktopChatSwitchingAndSidebarDetectionHelpers() {
        // 1) AXWebArea title cleaning
        XCTAssertEqual(ClaudeService.cleanChatTitle("Dynamic Island Mac-App - Claude"), "Dynamic Island Mac-App")
        XCTAssertEqual(ClaudeService.cleanChatTitle("Reiseplan — Claude"), "Reiseplan")
        XCTAssertNil(ClaudeService.cleanChatTitle("Claude"))
        XCTAssertNil(ClaudeService.cleanChatTitle("   "))

        // 2) Sidebar AXApplicationStatus recognition (DE + EN)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Läuft"), .running)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Running"), .running)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Generating"), .running)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Wartet"), .waiting)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Blockiert"), .waiting)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Needs input"), .waiting)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Warte auf Antwort"), .waiting, "Exact badge of the German Claude app")
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Berechtigungen erforderlich"), .waiting)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Benötigt Eingabe"), .waiting)
        XCTAssertEqual(ClaudeService.sidebarStatus(from: "Needs permissions"), .waiting)
        // Must NOT false-positive on finished/ready/connection badges
        XCTAssertNil(ClaudeService.sidebarStatus(from: "Fertig"))
        XCTAssertNil(ClaudeService.sidebarStatus(from: "Abgeschlossen"))
        XCTAssertNil(ClaudeService.sidebarStatus(from: "Bereit zur Überprüfung"))
        XCTAssertNil(ClaudeService.sidebarStatus(from: "Completed"))
        XCTAssertNil(ClaudeService.sidebarStatus(from: "MacBook Pro von Moritz, Verbunden"))

        // 3) Main-pane streaming indicators (survive Settings modal covering Stop button)
        XCTAssertTrue(ClaudeService.isStreamingIndicator(subrole: "AXDocumentArticle", description: "Nachricht wird gestreamt", statusText: nil))
        XCTAssertTrue(ClaudeService.isStreamingIndicator(subrole: "AXApplicationStatus", description: nil, statusText: "Claude antwortet"))
        XCTAssertTrue(ClaudeService.isStreamingIndicator(subrole: "AXApplicationStatus", description: "Claude is responding", statusText: nil))
        XCTAssertFalse(ClaudeService.isStreamingIndicator(subrole: "AXDocumentArticle", description: "Nachricht 32 von 34", statusText: nil))

        // 4) Simultaneous normal chat + active Claude Code session inside Claude Desktop -> BOTH must be visible
        let now = Date()
        let desktopTask = ClaudeTask(source: .desktop, title: "Normaler Chat", state: .running, startedAt: now)
        var activeDesktopCode = ClaudeSession(
            sessionId: "desktop-code-1",
            status: .working,
            project: "NotchIsland",
            cwd: "/tmp/ni",
            startedAt: now,
            updatedAt: now,
            title: "NotchIsland"
        )
        activeDesktopCode.entrypoint = "claude-desktop"
        let normalDesktopSession = DesktopSession(id: "desktop:Normaler Chat", name: "Normaler Chat", state: .running)
        XCTAssertTrue(
            ClaudeService.hasStandaloneTask(
                current: desktopTask,
                codeSessions: [activeDesktopCode],
                displayStatus: { $0.status },
                desktopSessions: [normalDesktopSession]
            ),
            "Normal background chat running alongside a Claude Desktop Code session must remain visible"
        )
    }
}
