import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Platzhalter als Live-Aktivität (macOS 27.3+): Die Pill sitzt ganz links neben der Notch, unter der Insel.
/// So bleibt rechts alles rechtsbündig, und macOS blendet trotzdem die selten genutzten Symbole aus.
enum SpacerPill {
    static var lastError: String?

    static var supported: Bool {
        #if canImport(ActivityKit)
        if #available(macOS 27.3, *) {
            return Bundle.main.bundleURL.appendingPathComponent("Contents/PlugIns/NotchIslandWidget.appex").path
                .withCString { access($0, F_OK) == 0 }
        }
        #endif
        return false
    }

    static var enabled: Bool {
        #if canImport(ActivityKit)
        if #available(macOS 27.3, *) { return ActivityAuthorizationInfo().areActivitiesEnabled }
        #endif
        return false
    }

    static var isActive: Bool {
        #if canImport(ActivityKit)
        if #available(macOS 27.3, *) { return !Activity<NotchSpacerAttributes>.activities.isEmpty }
        #endif
        return false
    }

    static var currentWidth: Double? {
        #if canImport(ActivityKit)
        if #available(macOS 27.3, *) { return Activity<NotchSpacerAttributes>.activities.first?.content.state.width }
        #endif
        return nil
    }

    /// Startet die Pill oder ändert ihre Breite.
    static func set(width: Double) {
        #if canImport(ActivityKit)
        guard #available(macOS 27.3, *) else { return }
        let state = NotchSpacerAttributes.ContentState(width: max(1, width.rounded()))
        if let a = Activity<NotchSpacerAttributes>.activities.first {
            guard a.content.state != state else { return }
            Task { await a.update(ActivityContent(state: state, staleDate: nil)) }
            return
        }
        do {
            _ = try Activity.request(attributes: NotchSpacerAttributes(), content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            lastError = nil
        } catch {
            lastError = "\(error)"
            DevBridge.log("Platzhalter-Pill: \(error)")
        }
        #endif
    }

    static func end() {
        #if canImport(ActivityKit)
        guard #available(macOS 27.3, *) else { return }
        for a in Activity<NotchSpacerAttributes>.activities {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
        #endif
    }

    /// Beim Beenden: Pill wirklich entfernen (sonst bliebe sie stehen).
    static func endSync() {
        #if canImport(ActivityKit)
        guard #available(macOS 27.3, *) else { return }
        let acts = Activity<NotchSpacerAttributes>.activities
        guard !acts.isEmpty else { return }
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            for a in acts { await a.end(nil, dismissalPolicy: .immediate) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.5)
        #endif
    }

    static func describe() -> String {
        "unterstützt=\(supported) erlaubt=\(enabled) aktiv=\(isActive) breite=\(currentWidth.map { "\(Int($0))" } ?? "–") fehler=\(lastError ?? "–")"
    }
}
