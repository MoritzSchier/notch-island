import SwiftUI

/// Welcher KI-Assistent eine Anfrage, Sitzung oder Aufgabe stellt.
enum AIProvider: String, Codable, Sendable {
    case claude
    case gemini

    var name: String {
        switch self {
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        }
    }

    var color: Color {
        switch self {
        case .claude: return .claude
        case .gemini: return .gemini
        }
    }
}

/// Vierstrahliger Gemini-Stern (viewBox 0 0 24 24) als Form für Tab, Karten und Notch.
struct GeminiLogo: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let ox = rect.midX - side / 2
        let oy = rect.midY - side / 2
        let c = side / 2
        // Sanft geschwungener 4-Spitzen-Stern (wie das offizielle Gemini-Spark-Symbol)
        let k = side * 0.276
        var p = Path()
        p.move(to: CGPoint(x: ox + c, y: oy))
        p.addCurve(
            to: CGPoint(x: ox + side, y: oy + c),
            control1: CGPoint(x: ox + c, y: oy + c - k),
            control2: CGPoint(x: ox + c + k, y: oy + c)
        )
        p.addCurve(
            to: CGPoint(x: ox + c, y: oy + side),
            control1: CGPoint(x: ox + c + k, y: oy + c),
            control2: CGPoint(x: ox + c, y: oy + c + k)
        )
        p.addCurve(
            to: CGPoint(x: ox, y: oy + c),
            control1: CGPoint(x: ox + c, y: oy + c + k),
            control2: CGPoint(x: ox + c - k, y: oy + c)
        )
        p.addCurve(
            to: CGPoint(x: ox + c, y: oy),
            control1: CGPoint(x: ox + c - k, y: oy + c),
            control2: CGPoint(x: ox + c, y: oy + c - k)
        )
        p.closeSubpath()
        return p
    }
}

/// Feststehendes Gemini-Logo für Tab-Leiste, Karten und Hinweise.
struct GeminiMark: View {
    var size: CGFloat = 16
    var color: Color = .gemini
    var body: some View {
        GeminiLogo()
            .fill(
                LinearGradient(
                    colors: [color, Color(red: 0.56, green: 0.44, blue: 0.99)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: size, height: size)
    }
}

/// Gemini-Stern in der kompakten Notch – dreht sich nur, solange aktiv gearbeitet wird.
struct GeminiGlyph: View {
    var size: CGFloat = 16
    var spinning = true

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !spinning)) { ctx in
            let angle = spinning ? ctx.date.timeIntervalSinceReferenceDate * 120 : 0
            GeminiMark(size: size)
                .rotationEffect(.degrees(angle.truncatingRemainder(dividingBy: 360)))
        }
        .frame(width: size + 2, height: size + 2)
    }
}
