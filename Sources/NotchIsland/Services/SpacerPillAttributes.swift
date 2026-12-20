#if canImport(ActivityKit)
import ActivityKit

/// Live-Aktivität, die nur Platz in der Menüleiste belegt (macOS 27.3+). Wird von der App und der
/// Widget-Erweiterung (Widget/LiveActivityWidget.swift) gemeinsam benutzt – der Typname muss gleich bleiben.
@available(macOS 27.3, *)
struct NotchSpacerAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var width: Double
    }
}
#endif
