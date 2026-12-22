import XCTest
import ApplicationServices
@testable import NotchIsland

/// Kompakte Form, Menüleisten-Platzhalter, Sitzungsliste und Timer-Reihenfolge – reine Rechnungen ohne Oberfläche.
final class LayoutAndListTests: XCTestCase {
    // MARK: Kleine Insel

    func testCompactShapeNeverCoversMenuBarIcons() {
        // Genug Platz: beide Flügel, zweites Symbol sichtbar
        let roomy = IslandModel.fitCompact(left: 57, right: 54, secondary: true, freeLeft: 270, freeRight: 200)
        XCTAssertEqual(roomy.mode, .normal)
        XCTAssertTrue(roomy.showsSecondary)
        // Rechts zu eng: Inhalt wandert nach links, rechts bleibt die Notch frei
        let tight = IslandModel.fitCompact(left: 57, right: 54, secondary: true, freeLeft: 270, freeRight: 40)
        XCTAssertEqual(tight.mode, .stackedLeft)
        XCTAssertEqual(tight.right, 0)
        // Beide Seiten eng: nur das Symbol
        let none = IslandModel.fitCompact(left: 32, right: 54, secondary: false, freeLeft: 45, freeRight: 10)
        XCTAssertEqual(none.mode, .iconOnly)
        XCTAssertEqual(none.left, 32)
        // Für jede Breite gilt: rechts nie über die Grenze
        for free in stride(from: CGFloat(0), through: 120, by: 5) {
            let s = IslandModel.fitCompact(left: 57, right: 54, secondary: true, freeLeft: 100, freeRight: free)
            XCTAssertLessThanOrEqual(s.right, free)
        }
    }

    func testCompactShapeWithoutMeasurementsKeepsBothWings() {
        let s = IslandModel.fitCompact(left: 32, right: 54, secondary: false, freeLeft: nil, freeRight: nil)
        XCTAssertEqual(s, IslandModel.CompactShape(left: 32, right: 54))
        XCTAssertEqual(s.shift, 11)
    }

    func testStatusDotsStayNarrow() {
        XCTAssertEqual(StatusDots.columns(3), 3)
        XCTAssertEqual(StatusDots.columns(6), 3)
        XCTAssertEqual(StatusDots.columns(20), 4)
        XCTAssertLessThanOrEqual(StatusDots.width(20), 60)
    }

    func testCompactDurationsStayShort() {
        XCTAssertEqual(formatCompact(249), "4:09")
        XCTAssertEqual(formatCompact(3599), "59:59")
        XCTAssertEqual(formatCompact(3900), "1 h 05")
    }

    func testSpacerIsWiderThanTheGapButBounded() {
        XCTAssertEqual(MenuBarManager.spacerLength(notchRight: 956, firstImportantX: 1191), 259)
        XCTAssertEqual(MenuBarManager.spacerLength(notchRight: 956, firstImportantX: 980), 120)
        XCTAssertEqual(MenuBarManager.spacerLength(notchRight: 956, firstImportantX: 1700), MenuBarManager.maxSpacer)
    }

    // MARK: Desktop-Chats

    private func window(_ chats: [(String, Bool)]) -> ClaudeService.DesktopWindowState {
        let el = AXUIElementCreateSystemWide()
        return .init(window: el, title: "", generating: chats.contains { $0.1 }, waiting: false,
                     sidebarChats: chats.map { .init(title: $0.0, generating: $0.1, waiting: false, button: nil) })
    }

    func testParallelChatFinishesWhileAnotherKeepsRunning() {
        var list: [DesktopSession] = []
        let t0 = Date()
        func scan(_ chats: [(String, Bool)], at s: TimeInterval, complete: Bool = true) -> [DesktopSession] {
            ClaudeService.mergeSessions(&list, windows: [window(chats)], app: "Claude", prefix: "d:", complete: complete, now: t0.addingTimeInterval(s))
        }
        XCTAssertTrue(scan([("A", true), ("B", true)], at: 0).isEmpty)
        XCTAssertTrue(scan([("B", true)], at: 60).isEmpty, "Kurze Pause zählt noch nicht")
        XCTAssertTrue(scan([("B", true)], at: 70, complete: false).isEmpty, "Abgebrochener Scan beweist nichts")
        let done = scan([("B", true)], at: 72)
        XCTAssertEqual(done.map(\.name), ["A"])
        XCTAssertEqual(list.first { $0.name == "A" }?.state, .done)
        XCTAssertEqual(list.first { $0.name == "B" }?.state, .running)
        XCTAssertEqual(done.first?.updatedAt, t0.addingTimeInterval(60), "Dauer ohne Schonfrist")
        // Läuft A wieder an, beginnt die Zeit neu
        _ = scan([("A", true), ("B", true)], at: 100)
        XCTAssertEqual(list.first { $0.name == "A" }?.startedAt, t0.addingTimeInterval(100))
    }

    func testSameChatFromAppAndClaudeCodeIsListedOnce() {
        let now = Date()
        var code = ClaudeSession(sessionId: "s1", status: .ready, project: "p", cwd: "/tmp/p", startedAt: now, updatedAt: now)
        code.title = "Meine App"
        code.entrypoint = "claude-desktop"
        let twin = DesktopSession(id: "desktop:meine app", name: "meine App ", state: .running, startedAt: now, updatedAt: now)
        let other = DesktopSession(id: "desktop:x", name: "Anderer Chat", state: .running, startedAt: now, updatedAt: now)
        let blank = DesktopSession(id: "desktop:Claude", name: "Claude", state: .running, startedAt: now, updatedAt: now)
        let items = ClaudeTabView.merge(code: [code], desktop: [twin, other, blank])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first { $0.id == "s1" }?.status, .working, "Die App zeigt den Chat als laufend")
        // Terminal-Sitzung gleichen Namens ist etwas anderes
        code.entrypoint = "cli"
        XCTAssertEqual(ClaudeTabView.merge(code: [code], desktop: [twin]).count, 2)
    }

    func testCompactIslandCountsWhatTheListShows() {
        let now = Date()
        func code(_ id: String, _ st: SessionStatus) -> ClaudeSession {
            var s = ClaudeSession(sessionId: id, status: st, project: id, cwd: "/tmp/" + id, startedAt: now, updatedAt: now)
            s.entrypoint = "cli"
            return s
        }
        func chat(_ n: String, _ st: DesktopSession.State, age: TimeInterval = 0) -> DesktopSession {
            DesktopSession(id: "desktop:" + n, name: n, state: st, startedAt: now, updatedAt: now.addingTimeInterval(-age))
        }
        // Zwei App-Chats und zwei Terminals laufen: vier, nicht zwei
        let l = ClaudeTabView.merge(code: [code("a", .working), code("b", .blocked), code("c", .ready)],
                                    desktop: [chat("X", .running), chat("Y", .waiting), chat("alt", .done, age: 400), chat("neu", .done, age: 20)])
        XCTAssertEqual(l.map(\.status).busyCount, 4)
        XCTAssertEqual(l.filter { $0.status == .done }.map(\.name), ["neu"], "Nach 5 Minuten zählt fertig nicht mehr")
        XCTAssertEqual(l.count, 7)
        // Neuer Chat ohne Namen neben ruhenden Sitzungen zählt
        XCTAssertEqual(ClaudeTabView.merge(code: [code("c", .ready)], desktop: [chat("Claude", .running)]).map(\.status).busyCount, 1)
    }

    func testTwoChatsWithTheSameNameAreTwo() {
        let el = AXUIElementCreateSystemWide()
        typealias Chat = ClaudeService.DesktopChatState
        let a = Chat(title: "Neuer Chat", generating: true, waiting: false, button: nil, url: "u/1")
        let b = Chat(title: "Neuer Chat", generating: true, waiting: false, button: nil, url: "u/2")
        XCTAssertFalse(ClaudeService.contains([a], b))
        XCTAssertTrue(ClaudeService.contains([a], a), "Angepinnt und unter „Letzte“: derselbe Chat")
        var w = ClaudeService.DesktopWindowState(window: el, title: "Anderer", generating: true, waiting: false)
        w.sidebarChats = [a, b]
        var list: [DesktopSession] = []
        for _ in 0..<2 { ClaudeService.mergeSessions(&list, windows: [w], app: "Claude", prefix: "d:", complete: true) }
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(Set(list.map(\.id)).count, 2)
        XCTAssertEqual(ClaudeTabView.merge(code: [], desktop: list).count, 2)
    }

    // MARK: Timer und Termine

    func testTimersSortRunningBeforePausedAndByRemainingTime() {
        let now = Date()
        let long = IslandTimer(label: "lang", duration: 600, endDate: now.addingTimeInterval(600))
        let short = IslandTimer(label: "kurz", duration: 60, endDate: now.addingTimeInterval(60))
        let paused = IslandTimer(label: "pause", duration: 60, endDate: now, pausedRemaining: 5)
        XCTAssertEqual(TimerService.ordered([paused, long, short], now: now).map(\.label), ["kurz", "lang", "pause"])
    }

    func testUpcomingMeetingBeatsLongRunningEvent() {
        let now = Date()
        func ev(_ t: String, _ a: TimeInterval, _ b: TimeInterval) -> CalendarService.AgendaEvent {
            .init(id: t, title: t, start: now.addingTimeInterval(a), end: now.addingTimeInterval(b), color: .red)
        }
        let work = ev("Arbeit", -3600, 6 * 3600), soon = ev("Meeting", 600, 1800), later = ev("Später", 2 * 3600, 3 * 3600)
        XCTAssertEqual(CalendarService.next(in: [work, soon, later], now: now)?.title, "Meeting")
        XCTAssertEqual(CalendarService.next(in: [work, later], now: now)?.title, "Arbeit")
    }

    func testScanPaceSlowsDownWhenIdle() {
        XCTAssertEqual(ScanPace.delay(duration: 0.1, busy: true), 0.9)
        XCTAssertEqual(ScanPace.delay(duration: 0.7, busy: false), 5.6, accuracy: 0.001)
        var p = ScanPace()
        let now = Date()
        p.finished(duration: 1, busy: false, now: now)
        XCTAssertFalse(p.isDue(front: false, now: now.addingTimeInterval(2)))
        XCTAssertTrue(p.isDue(front: true, now: now.addingTimeInterval(2)), "App nach vorn geholt: gleich nachsehen")
    }

    func testToolNamesAreReadable() {
        XCTAssertEqual(ToolName.readable("mcp__Claude_Code_iOS_Simulator__control"), "Claude Code iOS Simulator · control")
        XCTAssertEqual(ToolName.readable("Bash"), "Bash")
    }
}
