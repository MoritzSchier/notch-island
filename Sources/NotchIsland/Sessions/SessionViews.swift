import SwiftUI
import AppKit

extension SessionStatus {
    /// Ampelfarben: grau bereit, gelb arbeitet, rot wartet auf dich, grün fertig.
    var color: Color {
        switch self {
        case .ready: return Color.white.opacity(0.35)
        case .working: return Color(red: 1.0, green: 0.78, blue: 0.2)
        case .blocked: return Color(red: 1.0, green: 0.33, blue: 0.3)
        case .done: return Color(red: 0.3, green: 0.85, blue: 0.45)
        }
    }
}

struct SessionDot: View {
    let status: SessionStatus
    var size: CGFloat = 8

    var body: some View {
        Circle().fill(status.color).frame(width: size, height: size)
            .animation(.easeInOut(duration: 0.25), value: status)
    }
}
