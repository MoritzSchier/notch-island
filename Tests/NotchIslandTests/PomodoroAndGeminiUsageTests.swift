import XCTest
import Foundation
@testable import NotchIsland

final class PomodoroAndGeminiUsageTests: XCTestCase {

    // MARK: - 1. Gemini / Antigravity Usage (4 Fenster: 5h & Woche für Gemini & Claude)

    func testGeminiUsageParsesAllFourOfficialAgyBuckets() throws {
        let json = """
        {
          "conversation_id": "conv-123",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.25,
                      "reset_time": "2026-12-14T08:00:00Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.80,
                      "reset_time": "2026-12-08T17:30:00Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.60,
                      "reset_time": "2026-12-13T12:00:00Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1.0,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let windows = try XCTUnwrap(GeminiUsage.parse(data: Data(json.utf8)))
        XCTAssertEqual(windows.count, 4)

        // Deterministische Reihenfolge: [gemini-5h, gemini-weekly, claude-5h, claude-weekly]
        XCTAssertEqual(windows[0].group, .gemini)
        XCTAssertEqual(windows[0].kind, .fiveHour)
        XCTAssertEqual(windows[0].utilization, 20.0, accuracy: 0.01)
        XCTAssertEqual(windows[0].remainingPercent, 80.0, accuracy: 0.01)
        XCTAssertNotNil(windows[0].resetsAt)

        XCTAssertEqual(windows[1].group, .gemini)
        XCTAssertEqual(windows[1].kind, .weekly)
        XCTAssertEqual(windows[1].utilization, 75.0, accuracy: 0.01)
        XCTAssertEqual(windows[1].remainingPercent, 25.0, accuracy: 0.01)
        XCTAssertNotNil(windows[1].resetsAt)

        XCTAssertEqual(windows[2].group, .claude)
        XCTAssertEqual(windows[2].kind, .fiveHour)
        XCTAssertEqual(windows[2].utilization, 0.0, accuracy: 0.01)
        XCTAssertEqual(windows[2].remainingPercent, 100.0, accuracy: 0.01)
        XCTAssertNil(windows[2].resetsAt, "1970 epoch reset timestamp must map to nil")

        XCTAssertEqual(windows[3].group, .claude)
        XCTAssertEqual(windows[3].kind, .weekly)
        XCTAssertEqual(windows[3].utilization, 40.0, accuracy: 0.01)
        XCTAssertEqual(windows[3].remainingPercent, 60.0, accuracy: 0.01)
        XCTAssertNotNil(windows[3].resetsAt)
    }

    func testGeminiUsageParsesNDJSONAndFlatLocalFallback() throws {
        let ndjson = """
        {"type":"init","timestamp":"2026-12-08T12:00:00Z"}
        {"type":"command_result","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T16:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.1,"reset_time":"2026-12-12T10:00:00Z"}]}]}}}
        """
        let ndWindows = try XCTUnwrap(GeminiUsage.parse(data: Data(ndjson.utf8)))
        XCTAssertEqual(ndWindows.count, 2)
        XCTAssertEqual(ndWindows[0].group, .gemini)
        XCTAssertEqual(ndWindows[0].utilization, 50.0, accuracy: 0.01)
        XCTAssertEqual(ndWindows[1].group, .claude)
        XCTAssertEqual(ndWindows[1].kind, .weekly)
        XCTAssertEqual(ndWindows[1].utilization, 90.0, accuracy: 0.01)

        let flat = """
        {
          "gemini_5h": { "used_percentage": 15, "resets_at": "2026-12-08T15:00:00Z" },
          "gemini_weekly": { "used_percentage": 42, "resets_at": "2026-12-14T00:00:00Z" },
          "claude_5h": { "remaining_fraction": 0.9, "reset_time": "2026-12-08T16:30:00Z" },
          "claude_weekly": { "used_percentage": 88, "resets_at": "2026-12-14T00:00:00Z" }
        }
        """
        let flatWindows = try XCTUnwrap(GeminiUsage.parse(data: Data(flat.utf8)))
        XCTAssertEqual(flatWindows.count, 4)
        XCTAssertEqual(flatWindows.map { Int($0.utilization.rounded()) }, [15, 42, 10, 88])
    }

    // MARK: - 2. Semester-Planer Pomodoro Parsing & Wall-Clock Math

    func testSemesterPlanerPomodoroParsingAndWallClockMath() throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-08T12:00:00Z")!
        let cal = Calendar(identifier: .gregorian)
        let targetEnd = "2026-12-08T12:15:00Z" // +15m = 900s remaining
        let startedToday = "2026-12-08T09:00:00Z"
        let endedToday = "2026-12-08T09:45:00Z"
        let yesterdayStart = "2026-12-07T14:00:00Z"
        let yesterdayEnd = "2026-12-07T14:30:00Z"

        let json = """
        {
          "courses": [
            { "id": "C1", "name": "Lineare Algebra II", "short": "LinAlg", "colorHex": "#E05D44", "archived": false },
            { "id": "C2", "name": "Alte Vorlesung", "short": "Alt", "colorHex": "#999999", "archived": true }
          ],
          "focusSessions": [
            { "id": "S1", "kind": "focus", "area": "uni", "courseID": "C1", "startedAt": "\(startedToday)", "endedAt": "\(endedToday)", "actualSeconds": 2700 },
            { "id": "S2", "kind": "pause", "area": "uni", "startedAt": "\(startedToday)", "endedAt": "\(endedToday)", "actualSeconds": 300 },
            { "id": "S3", "kind": "focus", "area": "uni", "startedAt": "\(yesterdayStart)", "endedAt": "\(yesterdayEnd)", "actualSeconds": 1800 }
          ],
          "activeTimer": {
            "sessionID": "T1",
            "phase": "running",
            "mode": "focus",
            "area": "uni",
            "courseID": "C1",
            "intention": "Blatt 5",
            "plannedSeconds": 1800,
            "startedAt": "2026-12-08T11:45:00Z",
            "targetEndDate": "\(targetEnd)",
            "accumulatedSeconds": 0,
            "lastResumeDate": "2026-12-08T11:45:00Z",
            "updatedAt": "2026-12-08T11:45:00Z"
          }
        }
        """

        let parsed = try XCTUnwrap(SemesterPlanerPomodoro.parseDataJSON(Data(json.utf8), now: now, calendar: cal))
        XCTAssertEqual(parsed.courses.count, 1, "Archived courses must be excluded")
        XCTAssertEqual(parsed.courses.first?.displayName, "LinAlg")

        XCTAssertEqual(parsed.todaySessionCount, 1, "Only today's focus sessions count toward daily focus")
        XCTAssertEqual(parsed.todayFocusSeconds, 2700)

        let active = try XCTUnwrap(parsed.active)
        XCTAssertEqual(active.categoryName, "Lineare Algebra II")
        XCTAssertEqual(active.colorHex, "#E05D44")
        XCTAssertEqual(active.remainingSeconds(at: now), 900)
        XCTAssertEqual(active.progress(at: now), 0.5, accuracy: 0.01)
        XCTAssertEqual(active.formattedRemaining(at: now), "15:00")
        XCTAssertFalse(active.isOvertime(at: now))

        // 2 Minuten überzogen -> Überzeit
        let overtimeNow = now.addingTimeInterval(15 * 60 + 125)
        XCTAssertTrue(active.isOvertime(at: overtimeNow))
        XCTAssertEqual(active.formattedRemaining(at: overtimeNow), "+02:05")
    }

    // MARK: - 3. Opt-In Fokus Tab & Smart Routing

    func testPomodoroTabDefaultVisibilityAndSmartRouting() {
        XCTAssertEqual(ActivityKind.pomodoroTab(standaloneVisible: true), .pomodoro)
        XCTAssertEqual(ActivityKind.pomodoroTab(standaloneVisible: false), .agenda)
        XCTAssertTrue(IslandTab.allCases.contains(.pomodoro))
    }
}
