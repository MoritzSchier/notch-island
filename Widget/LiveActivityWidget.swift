import WidgetKit
import SwiftUI
import ActivityKit

/// Widget-Erweiterung von Notch Island: zeichnet die Live-Aktivität „Platzhalter“ als leere schwarze Pill
/// direkt rechts neben der Notch. Sie füllt den Platz, damit macOS selten genutzte Symbole ausblendet
/// und alles Übrige rechtsbündig bleibt; die Insel liegt darüber.
@main
struct NotchIslandWidgets: WidgetBundle {
    var body: some Widget { SpacerActivityWidget() }
}

struct SpacerActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NotchSpacerAttributes.self) { _ in
            Color.clear.frame(height: 1)
                .activityBackgroundTint(Color.clear)
                .activitySystemActionForegroundColor(Color.clear)
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) { EmptyView() }
            } compactLeading: {
                Color.clear.frame(width: max(1, ctx.state.width), height: 1)
            } compactTrailing: {
                Color.clear.frame(width: 1, height: 1)
            } minimal: {
                Color.clear.frame(width: 1, height: 1)
            }
            .keylineTint(Color.clear)
        }
    }
}
