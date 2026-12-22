import ApplicationServices
import XCTest
@testable import NotchIsland

/// Anfragen aus Chats und Sessions, die gerade nicht offen sind.
final class WaitingRequestTests: XCTestCase {
    private let el = AXUIElementCreateSystemWide()

    private func window(_ title: String, prompt: Bool = false, chats: [(String, waiting: Bool)]) -> ClaudeService.DesktopWindowState {
        var w = ClaudeService.DesktopWindowState(window: el, title: title, generating: false, waiting: prompt)
        w.hasPrompt = prompt
        w.sidebarChats = chats.map { .init(title: $0.0, generating: !$0.waiting, waiting: $0.waiting, button: el) }
        return w
    }

    func testSidebarLabelCarriesStatus() {
        XCTAssertEqual(ClaudeService.splitSidebarLabel("Reiseplan Warte auf Antwort", title: "Reiseplan")?.status, .waiting)
        XCTAssertEqual(ClaudeService.splitSidebarLabel("Reiseplan Läuft", title: "Reiseplan")?.status, .running)
        XCTAssertEqual(ClaudeService.splitSidebarLabel("Reiseplan Warte auf Antwort", title: nil)?.title, "Reiseplan")
        XCTAssertNil(ClaudeService.splitSidebarLabel("Warte auf Antwort", title: "Warte auf Antwort"), "A chat merely named like a status is not waiting")
        XCTAssertNil(ClaudeService.splitSidebarLabel("Reiseplan", title: "Reiseplan"))
    }

    func testClosedChatIsReportedUntilAnswered() {
        var t = WaitingTracker()
        t.scanned([window("Anderer Chat", chats: [("Reiseplan", true), ("Bericht", false)])], complete: true, claudeInFront: true)
        XCTAssertEqual(t.visible(covered: []).map(\.title), ["Reiseplan"], "A closed chat must be reported even while Claude is in front")
        // Abgebrochener Durchlauf: Anfrage bleibt
        t.scanned([], complete: false, claudeInFront: false)
        XCTAssertEqual(t.visible(covered: []).count, 1)
        // Beantwortet: weg
        t.scanned([window("Anderer Chat", chats: [("Reiseplan", false)])], complete: true, claudeInFront: false)
        XCTAssertTrue(t.visible(covered: []).isEmpty)
    }

    func testReadableRequestReplacesPlaceholder() {
        var t = WaitingTracker()
        t.scanned([window("Reiseplan", prompt: true, chats: [("Reiseplan", true)])], complete: true, claudeInFront: false)
        XCTAssertTrue(t.visible(covered: []).isEmpty)
        t.scanned([window("X", chats: [("Reiseplan", true)])], complete: true, claudeInFront: false)
        XCTAssertTrue(t.visible(covered: ["reiseplan"]).isEmpty, "A hook request of the same chat already covers it")
    }

    func testOpenChatWithUnreadableRequestNeedsGrace() {
        let now = Date()
        var t = WaitingTracker()
        let w = window("Reiseplan", chats: [("Reiseplan", true)])
        t.scanned([w], complete: true, claudeInFront: true, now: now)
        XCTAssertTrue(t.visible(covered: [], now: now.addingTimeInterval(10)).isEmpty, "User is looking at it")
        t.scanned([w], complete: true, claudeInFront: false, now: now)
        XCTAssertTrue(t.visible(covered: [], now: now.addingTimeInterval(1)).isEmpty)
        XCTAssertEqual(t.visible(covered: [], now: now.addingTimeInterval(4)).count, 1)
    }

    func testSnoozeLastsUntilChatStopsWaiting() {
        var t = WaitingTracker()
        let waiting = window("X", chats: [("Reiseplan", true)])
        t.scanned([waiting], complete: true, claudeInFront: false)
        t.snooze(t.chats[0].key)
        t.scanned([waiting], complete: true, claudeInFront: false)
        XCTAssertTrue(t.visible(covered: []).isEmpty)
        t.scanned([window("X", chats: [("Reiseplan", false)])], complete: true, claudeInFront: false)
        t.scanned([waiting], complete: true, claudeInFront: false)
        XCTAssertEqual(t.visible(covered: []).count, 1, "A new request must show up again")
    }

    func testJustAnsweredChatDoesNotComeBack() {
        let now = Date()
        var t = WaitingTracker()
        t.scanned([window("X", chats: [("Reiseplan", true)])], complete: true, claudeInFront: false, now: now)
        t.answered(title: "Reiseplan", now: now)
        XCTAssertTrue(t.visible(covered: [], now: now.addingTimeInterval(5)).isEmpty)
        XCTAssertEqual(t.visible(covered: [], now: now.addingTimeInterval(11)).count, 1)
    }

    func testNotificationWorksWithoutAnyWindow() {
        let now = Date()
        var t = WaitingTracker()
        t.noted(title: "Reiseplan", reason: "Claude benötigt deine Eingabe, um fortzufahren", now: now)
        t.scanned([], complete: false, claudeInFront: false, now: now)
        XCTAssertEqual(t.visible(covered: [], now: now).map(\.title), ["Reiseplan"])
        // Erscheint derselbe Chat in der Seitenleiste, bleibt es bei einer Anfrage
        t.scanned([window("X", chats: [("Reiseplan", true)])], complete: true, claudeInFront: false, now: now)
        XCTAssertEqual(t.visible(covered: [], now: now).map(\.origin), [.chat])
        t.noted(title: "Bericht", reason: "", now: now)
        t.scanned([], complete: false, claudeInFront: false, now: now.addingTimeInterval(WaitingTracker.noteLifetime + 1))
        XCTAssertFalse(t.visible(covered: [], now: now.addingTimeInterval(WaitingTracker.noteLifetime + 1)).contains { $0.title == "Bericht" })
    }

    func testNoteTexts() {
        XCTAssertEqual(WaitingTracker.parseNote(title: "Reiseplan", body: "Claude benötigt deine Eingabe, um fortzufahren")?.title, "Reiseplan")
        XCTAssertEqual(WaitingTracker.parseNote(title: "Claude benötigt deine Erlaubnis", body: "Befehl ausführen")?.reason, "Befehl ausführen")
        XCTAssertEqual(WaitingTracker.parseNote(title: "Claude", body: "Claude needs your input to continue")?.title, "")
        XCTAssertNil(WaitingTracker.parseNote(title: "Reiseplan", body: "Die Antwort ist fertig"))
        XCTAssertNil(WaitingTracker.parseNote(title: "Scheduled task completed", body: "Morning brief"))
    }

    func testCodeSessionsWithoutHook() {
        let now = Date()
        func session(_ id: String, needsAnswer: Bool?, age: TimeInterval = 10) -> ClaudeSession {
            var s = ClaudeSession(sessionId: id, status: .blocked, project: id, cwd: "/tmp", startedAt: now, updatedAt: now.addingTimeInterval(-age))
            s.needsAnswer = needsAnswer
            return s
        }
        let all = [session("plan", needsAnswer: true), session("apifehler", needsAnswer: false), session("hook", needsAnswer: true), session("neu", needsAnswer: true, age: 1)]
        let r = ClaudeService.codeRequests(all, pending: ["hook"], now: now)
        XCTAssertEqual(r.map(\.title), ["plan"])
        var t = WaitingTracker()
        t.snoozeCode("plan", now: now)
        t.setCode(r, now: now.addingTimeInterval(5))
        XCTAssertTrue(t.visible(covered: []).isEmpty, "Handed back to the terminal on purpose")
        t.setCode([], now: now.addingTimeInterval(60))
        t.setCode(r, now: now.addingTimeInterval(61))
        XCTAssertEqual(t.visible(covered: []).count, 1)
    }

    func testHeadlineJoinsFragments() {
        let h = PermissionScanner.headline(["Claude möchte", "change_directory", "verwenden.", "Ordner: ~/Projekt"], dialogName: nil)
        XCTAssertEqual(h.title, "Claude möchte change_directory verwenden.")
        XCTAssertEqual(h.rest, ["Ordner: ~/Projekt"])
        XCTAssertEqual(PermissionScanner.headline(["Darf Claude diesen Befehl auf deinem Computer ausführen", "ls"], dialogName: nil).rest, ["ls"])
    }

    func testOldHookTimeoutTriggersMigration() {
        func cfg(_ t: Int) -> String { "{\"hooks\":{\"PermissionRequest\":[{\"hooks\":[{\"command\":\"/x/notch-mcp --hook permission\",\"timeout\":\(t)}]}]}}" }
        XCTAssertTrue(ClaudeHookMigration.permissionTimeoutIsOld(cfg(600)))
        XCTAssertFalse(ClaudeHookMigration.permissionTimeoutIsOld(cfg(21600)))
        XCTAssertFalse(ClaudeHookMigration.permissionTimeoutIsOld("{}"))
    }
}
