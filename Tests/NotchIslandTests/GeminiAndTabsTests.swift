import XCTest
import Foundation
import ApplicationServices
@testable import NotchIsland

final class GeminiAndTabsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchIslandGeminiTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func notchMCPURL() throws -> URL {
        var dir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        for _ in 0..<4 {
            let candidate = dir.appendingPathComponent("notch-mcp")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            dir.deleteLastPathComponent()
        }
        throw XCTSkip("notch-mcp binary not found in build products directory")
    }

    // MARK: - 1. Cross-Notch Left/Right Tab Placement

    func testPlaceTabMovesTabsAcrossNotchAndPreservesLeftToRightOrder() {
        let model = IslandModel.shared
        let savedOrder = UserDefaults.standard.stringArray(forKey: "tabOrder")
        let savedRight = UserDefaults.standard.stringArray(forKey: "rightTabs")
        let savedHidden = UserDefaults.standard.stringArray(forKey: "hiddenTabs")
        defer {
            if let savedOrder { UserDefaults.standard.set(savedOrder, forKey: "tabOrder") }
            else { UserDefaults.standard.removeObject(forKey: "tabOrder") }
            if let savedRight { UserDefaults.standard.set(savedRight, forKey: "rightTabs") }
            else { UserDefaults.standard.removeObject(forKey: "rightTabs") }
            if let savedHidden { UserDefaults.standard.set(savedHidden, forKey: "hiddenTabs") }
            else { UserDefaults.standard.removeObject(forKey: "hiddenTabs") }
            model.resetTabOrder()
        }

        model.hiddenTabs = []
        model.resetTabOrder()

        XCTAssertTrue(model.orderedTabs.contains(.gemini), "Gemini tab must be present by default")
        XCTAssertFalse(model.isRightTab(.gemini))
        XCTAssertTrue(model.isRightTab(.widgets))

        // Drag `.gemini` from left side across the notch to slot 0 on the right side
        let movedRight = model.placeTab(.gemini, rightSide: true, index: 0)
        XCTAssertTrue(movedRight)
        XCTAssertTrue(model.isRightTab(.gemini))
        XCTAssertEqual(model.rightOrderedTabs.first, .gemini)
        XCTAssertFalse(model.leftTabs.contains(.gemini))

        // Calling placeTab again with identical position returns false (no redundant haptics)
        XCTAssertFalse(model.placeTab(.gemini, rightSide: true, index: 0))

        // Reorder `.gemini` within the right side to slot 2
        XCTAssertTrue(model.placeTab(.gemini, rightSide: true, index: 2))
        XCTAssertEqual(model.rightOrderedTabs[2], .gemini)

        // Trackpad swipe order (`orderedTabs`) must strictly equal leftTabs + rightOrderedTabs
        XCTAssertEqual(model.orderedTabs, model.leftTabs + model.rightOrderedTabs)

        // Drag `.gemini` back to the left side at slot 1
        XCTAssertTrue(model.placeTab(.gemini, rightSide: false, index: 1))
        XCTAssertFalse(model.isRightTab(.gemini))
        XCTAssertEqual(model.leftTabs[1], .gemini)
    }

    // MARK: - 2. Antigravity Installer & Full Hook Lifecycle

    func testAntigravityInstallerAndHookStateMachine() throws {
        let mcp = try notchMCPURL()
        let sessionsDir = tempDir.appendingPathComponent("gemini-sessions")
        let hooksURL = tempDir.appendingPathComponent("config/hooks.json")
        let mcpURL = tempDir.appendingPathComponent("config/mcp_config.json")

        @discardableResult
        func runMCP(_ args: [String], stdin: [String: Any]? = nil) throws -> [String: Any] {
            let p = Process()
            p.executableURL = mcp
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["NOTCH_GEMINI_SESSIONS_DIR"] = sessionsDir.path
            env["NOTCH_ANTIGRAVITY_HOOKS"] = hooksURL.path
            env["NOTCH_ANTIGRAVITY_MCP"] = mcpURL.path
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
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            if data.isEmpty || !args.contains("--hook") { return [:] }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 1) Install Antigravity hooks & MCP config
        _ = try runMCP(["--install-antigravity"])
        let hooksCfg = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])
        let notchHook = try XCTUnwrap(hooksCfg["notch-island"] as? [String: Any])
        XCTAssertEqual(notchHook["enabled"] as? Bool, true)
        for ev in ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"] {
            XCTAssertNotNil(notchHook[ev], "Antigravity hook missing \(ev)")
        }
        let mcpCfg = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: mcpURL)) as? [String: Any])
        let servers = try XCTUnwrap(mcpCfg["mcpServers"] as? [String: Any])
        XCTAssertNotNil(servers["notch-island"])

        func loadSessions() -> [GeminiSession] {
            GeminiSessionLoader.load(
                directory: sessionsDir,
                pruneStaleFiles: false,
                isAlive: { _ in true },
                antigravityRunning: { true }
            )
        }

        // 2) SessionStart -> PreInvocation -> sandboxed run_command (auto-allows!) -> PostToolUse -> Stop
        _ = try runMCP(["--hook", "antigravity", "SessionStart"], stdin: [
            "conversationId": "conv-42",
            "cwd": "/Users/test/notch-island",
        ])
        XCTAssertEqual(loadSessions().first?.status, .ready)
        XCTAssertEqual(loadSessions().first?.kind, .antigravity)

        _ = try runMCP(["--hook", "antigravity", "PreInvocation"], stdin: [
            "conversationId": "conv-42",
            "cwd": "/Users/test/notch-island",
            "lastUserInput": "Implementiere Gemini & Antigravity\nin einem Fenster",
        ])
        var s = try XCTUnwrap(loadSessions().first)
        XCTAssertEqual(s.status, .working)
        XCTAssertEqual(s.prompt, "Implementiere Gemini & Antigravity in einem Fenster")

        // Sandboxed run_command (BypassSandbox: false) must auto-allow immediately without blocking
        let sandboxDecision = try runMCP(["--hook", "antigravity-permission"], stdin: [
            "conversationId": "conv-42",
            "cwd": "/Users/test/notch-island",
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "swift test", "BypassSandbox": false, "toolSummary": "Run Swift tests"],
            ],
        ])
        XCTAssertEqual(sandboxDecision["decision"] as? String, "allow")
        XCTAssertEqual(loadSessions().first?.tool, "run_command · Run Swift tests")

        // Stop with USER_CANCELED -> ready
        let cancelOut = try runMCP(["--hook", "antigravity", "Stop"], stdin: [
            "conversationId": "conv-42",
            "terminationReason": "USER_CANCELED",
        ])
        XCTAssertEqual(cancelOut["decision"] as? String, "allow")
        XCTAssertEqual(loadSessions().first?.status, .ready)

        // Stop with ERROR -> blocked with error message
        _ = try runMCP(["--hook", "antigravity", "Stop"], stdin: [
            "conversationId": "conv-42",
            "terminationReason": "ERROR",
            "error": "Quota exceeded",
        ])
        s = try XCTUnwrap(loadSessions().first)
        XCTAssertEqual(s.status, .blocked)
        XCTAssertEqual(s.message, "Quota exceeded")

        // PostToolUse sets tool, then a new turn PreInvocation with a new prompt must clear stale tool
        _ = try runMCP(["--hook", "antigravity", "PostToolUse"], stdin: [
            "conversationId": "conv-42",
            "cwd": "/Users/test/notch-island",
            "toolCall": ["name": "read_file", "args": ["Path": "/Users/test/notch-island/README.md"]],
        ])
        XCTAssertEqual(loadSessions().first?.tool, "read_file · README.md")

        _ = try runMCP(["--hook", "antigravity", "PreInvocation"], stdin: [
            "conversationId": "conv-42",
            "cwd": "/Users/test/notch-island",
            "lastUserInput": "Run background check",
        ])
        XCTAssertNil(loadSessions().first?.tool, "New turn PreInvocation must clear stale tool from previous turn")

        let bgStopOut = try runMCP(["--hook", "antigravity", "Stop"], stdin: [
            "conversationId": "conv-42",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": false,
        ])
        XCTAssertEqual(bgStopOut["decision"] as? String, "allow")
        XCTAssertEqual(loadSessions().first?.status, .working, "Stop with fullyIdle=false must keep session working")

        // Stop with NO_TOOL_CALL & fullyIdle=true -> done
        _ = try runMCP(["--hook", "antigravity", "Stop"], stdin: [
            "conversationId": "conv-42",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": true,
        ])
        XCTAssertEqual(loadSessions().first?.status, .done)
    }

    // MARK: - 3. Gemini CLI Installer, Hook Lifecycle & Both Together in GeminiSessionStore

    func testGeminiCLIInstallerAndUnifiedSessionLoadingWithAntigravity() throws {
        let mcp = try notchMCPURL()
        let sessionsDir = tempDir.appendingPathComponent("unified-sessions")
        let settingsURL = tempDir.appendingPathComponent("settings.json")

        @discardableResult
        func runMCP(_ args: [String], stdin: [String: Any]? = nil) throws -> [String: Any] {
            let p = Process()
            p.executableURL = mcp
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["NOTCH_GEMINI_SESSIONS_DIR"] = sessionsDir.path
            env["NOTCH_GEMINI_SETTINGS"] = settingsURL.path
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
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            if data.isEmpty || !args.contains("--hook") { return [:] }
            // Gemini CLI strict JSON rule: stdout MUST always parse as JSON!
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        _ = try runMCP(["--install-gemini-cli"])
        let cfg = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        let hooks = try XCTUnwrap(cfg["hooks"] as? [String: Any])
        for ev in ["SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "Notification", "AfterAgent", "SessionEnd"] {
            XCTAssertNotNil(hooks[ev], "Gemini CLI hook missing \(ev)")
        }

        // Start one Antigravity session AND one Gemini CLI session in the same directory
        _ = try runMCP(["--hook", "antigravity", "PreInvocation"], stdin: [
            "conversationId": "agy-1",
            "cwd": "/Users/test/AppA",
            "lastUserInput": "Audit iOS architecture",
        ])
        _ = try runMCP(["--hook", "gemini-cli", "SessionStart"], stdin: [
            "session_id": "cli-1",
            "cwd": "/Users/test/AppB",
        ])
        _ = try runMCP(["--hook", "gemini-cli", "BeforeAgent"], stdin: [
            "session_id": "cli-1",
            "cwd": "/Users/test/AppB",
            "prompt": "Run backend migrations",
        ])
        _ = try runMCP(["--hook", "gemini-cli", "AfterAgent"], stdin: [
            "session_id": "cli-1",
            "cwd": "/Users/test/AppB",
        ])

        let unified = GeminiSessionLoader.load(
            directory: sessionsDir,
            pruneStaleFiles: false,
            isAlive: { _ in true },
            antigravityRunning: { true }
        )
        XCTAssertEqual(unified.count, 2, "Both Antigravity and Gemini CLI sessions must load into the unified store")
        XCTAssertEqual(unified.map(\.sessionId), ["gcli-cli-1", "agy-agy-1"], "Fresh done sorts ahead of working")
        XCTAssertEqual(unified[0].sourceLabel, "Gemini CLI")
        XCTAssertEqual(unified[0].prompt, "Run backend migrations")
        XCTAssertEqual(unified[1].sourceLabel, "Antigravity")
        XCTAssertEqual(unified[1].prompt, "Audit iOS architecture")

        // SessionEnd cleans up Gemini CLI session
        _ = try runMCP(["--hook", "gemini-cli", "SessionEnd"], stdin: ["session_id": "cli-1"])
        let remaining = GeminiSessionLoader.load(
            directory: sessionsDir,
            pruneStaleFiles: false,
            isAlive: { _ in true },
            antigravityRunning: { true }
        )
        XCTAssertEqual(remaining.map(\.sessionId), ["agy-agy-1"])
    }

    // MARK: - 4. Live IPC Question & Permission Handshake for Antigravity (Gemini Provider)

    func testLiveAntigravityQuestionAndElevatedPermissionHandshake() throws {
        let mcp = try notchMCPURL()
        let oldDir = HookChannel.dir
        let customHookDir = tempDir.appendingPathComponent("gemini-ipc")
        let sessionsDir = tempDir.appendingPathComponent("ipc-sessions")
        try FileManager.default.createDirectory(at: customHookDir, withIntermediateDirectories: true)
        HookChannel.dir = customHookDir
        defer { HookChannel.dir = oldDir }

        let claude = ClaudeService.shared

        // Spawn `notch-mcp --hook antigravity-question`
        let p = Process()
        p.executableURL = mcp
        p.arguments = ["--hook", "antigravity-question"]
        var env = ProcessInfo.processInfo.environment
        env["NOTCH_HOOK_DIR"] = customHookDir.path
        env["NOTCH_GEMINI_SESSIONS_DIR"] = sessionsDir.path
        p.environment = env
        let inPipe = Pipe()
        let outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = Pipe()
        try p.run()

        let questionPayload: [String: Any] = [
            "conversationId": "agy-q1",
            "cwd": "/tmp/notch-island",
            "toolCall": [
                "name": "ask_question",
                "args": [
                    "questions": [
                        [
                            "question": "Layout wählen?",
                            "is_multi_select": false,
                            "options": ["Ein Fenster", "Zwei Tabs"],
                        ],
                    ],
                ],
            ],
        ]
        inPipe.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: questionPayload))
        try inPipe.fileHandleForWriting.close()

        var reqId: String?
        let deadline = Date().addingTimeInterval(2.0)
        while reqId == nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let files = (try? FileManager.default.contentsOfDirectory(atPath: customHookDir.path)) ?? []
            if let f = files.first(where: { $0.hasPrefix("req-") && $0.hasSuffix(".json") }) {
                reqId = String(f.dropFirst(4).dropLast(5))
            }
        }
        let id = try XCTUnwrap(reqId)

        claude.addCodeRequest(id: id, kind: .question)
        XCTAssertEqual(claude.permission?.provider, .gemini)
        XCTAssertEqual(claude.pendingGeminiSessions, Set(["agy-agy-q1"]))
        XCTAssertTrue(claude.pendingSessions.isEmpty, "Gemini prompts must not pollute Claude pendingSessions")

        let opt = try XCTUnwrap(claude.permission?.options.first { $0.label == "Ein Fenster" })
        claude.respond(opt)

        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with: outPipe.fileHandleForReading.readDataToEndOfFile()) as? [String: Any])
        XCTAssertEqual(out["decision"] as? String, "deny")
        XCTAssertTrue((out["reason"] as? String ?? "").contains("Ein Fenster"))
        XCTAssertTrue(claude.pendingGeminiSessions.isEmpty)
    }

    // MARK: - 5. Urgency Priority (Claude vs Gemini) & Gemini Detection Helpers

    func testAIActivityUrgencyPriorityGivesWorkingGeminiPrecedenceOverDoneClaude() {
        // 1) Claude only has a finished (.done) session while Antigravity is actively working -> Gemini MUST win!
        let workingGemini = IslandModel.prioritizeAIActivities(
            claudeStandaloneActive: false,
            claudeStandaloneWaiting: false,
            claudeCodeStatus: .done,
            geminiDesktopActive: false,
            geminiDesktopWaiting: false,
            geminiSessionStatus: .working,
            frontmostBundleID: Const.claudeBundle
        )
        XCTAssertEqual(workingGemini, [.geminiSessions, .sessions])

        // 2) Antigravity finished (.done) while Gemini.app is actively running -> `.gemini` MUST win!
        let workingGeminiApp = IslandModel.prioritizeAIActivities(
            claudeStandaloneActive: false,
            claudeStandaloneWaiting: false,
            claudeCodeStatus: .done,
            geminiDesktopActive: true,
            geminiDesktopWaiting: false,
            geminiSessionStatus: .done,
            frontmostBundleID: Const.geminiBundle
        )
        XCTAssertEqual(workingGeminiApp.first, .gemini)

        // 3) Claude Code finished (.done) while Claude Desktop normal chat is running -> `.claude` MUST win!
        let workingClaudeChat = IslandModel.prioritizeAIActivities(
            claudeStandaloneActive: true,
            claudeStandaloneWaiting: false,
            claudeCodeStatus: .done,
            geminiDesktopActive: false,
            geminiDesktopWaiting: false,
            geminiSessionStatus: nil,
            frontmostBundleID: Const.claudeBundle
        )
        XCTAssertEqual(workingClaudeChat, [.claude, .sessions])

        // 4) Claude is working while Gemini is blocked (needs user input) -> blocked Gemini MUST win!
        let blockedGemini = IslandModel.prioritizeAIActivities(
            claudeStandaloneActive: true,
            claudeStandaloneWaiting: false,
            claudeCodeStatus: nil,
            geminiDesktopActive: false,
            geminiDesktopWaiting: false,
            geminiSessionStatus: .blocked,
            frontmostBundleID: Const.claudeBundle
        )
        XCTAssertEqual(blockedGemini, [.geminiSessions, .claude])

        // 5) Both actively working -> frontmost app takes primary slot while the other stays for SecondaryBubble
        let bothWorkingAgyFront = IslandModel.prioritizeAIActivities(
            claudeStandaloneActive: true,
            claudeStandaloneWaiting: false,
            claudeCodeStatus: nil,
            geminiDesktopActive: false,
            geminiDesktopWaiting: false,
            geminiSessionStatus: .working,
            frontmostBundleID: Const.antigravityBundle
        )
        XCTAssertEqual(bothWorkingAgyFront, [.geminiSessions, .claude])

        let bothWorkingClaudeFront = IslandModel.prioritizeAIActivities(
            claudeStandaloneActive: true,
            claudeStandaloneWaiting: false,
            claudeCodeStatus: nil,
            geminiDesktopActive: false,
            geminiDesktopWaiting: false,
            geminiSessionStatus: .working,
            frontmostBundleID: Const.claudeBundle
        )
        XCTAssertEqual(bothWorkingClaudeFront, [.claude, .geminiSessions])
    }

    func testGeminiDetectionHelpersAndDeadPidSessionHealing() throws {
        // 1) Gemini.app title, stop control & generating indicators
        XCTAssertEqual(GeminiService.cleanChatTitle("Reiseplanung - Gemini"), "Reiseplanung")
        XCTAssertNil(GeminiService.cleanChatTitle("Gemini"))
        XCTAssertTrue(GeminiService.isStopControl(label: "Antwort stoppen", identifier: nil))
        XCTAssertTrue(GeminiService.isStopControl(label: "", identifier: "CHAT_INPUT_STOP_RESPONSE"))
        XCTAssertFalse(GeminiService.isStopControl(label: "Live stoppen", identifier: nil))
        XCTAssertFalse(GeminiService.isStopControl(label: "Kamera stoppen", identifier: nil))
        XCTAssertTrue(GeminiService.isGeneratingIndicator(role: kAXProgressIndicatorRole as String, subrole: nil, description: "Gemini denkt nach", value: nil))
        XCTAssertFalse(GeminiService.isGeneratingIndicator(role: kAXProgressIndicatorRole as String, subrole: nil, description: "Upload 50 %", value: nil))

        // 2) Dead-PID working Antigravity session heals to .ready instead of staying stuck yellow forever
        let dir = tempDir.appendingPathComponent("dead-pid-agy")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date()
        let stuck = GeminiSession(
            sessionId: "agy-stale",
            kind: .antigravity,
            status: .working,
            project: "NotchIsland",
            cwd: "/tmp/ni",
            tool: "run_command · swift test",
            pid: 999_999,
            startedAt: now.addingTimeInterval(-300),
            updatedAt: now.addingTimeInterval(-60)
        )
        try SessionCoding.encoder().encode(stuck).write(to: dir.appendingPathComponent("agy-stale.json"))

        let healed = GeminiSessionLoader.load(
            directory: dir,
            now: now,
            pruneStaleFiles: false,
            isAlive: { _ in false },
            antigravityRunning: { true }
        )
        let session = try XCTUnwrap(healed.first)
        XCTAssertEqual(session.status, .ready, "Dead Antigravity process must not leave a session stuck in .working")
        XCTAssertNil(session.tool)
    }
}
