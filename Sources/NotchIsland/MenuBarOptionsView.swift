import SwiftUI
import AppKit

/// Einstellungen › Menüleiste: selten genutzte Symbole ins Notch-Island-Menü, wichtige bleiben oben.
struct MenuBarOptionsView: View {
    @AppStorage(MenuBarManager.enabledKey) private var enabled = false
    @ObservedObject private var mb = MenuBarManager.shared
    @State private var tick = 0
    @State private var message: String?
    private let refresh = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            if !mb.available {
                Section {
                    Label(tr("Benötigt macOS 27 – dort verwaltet das System die Symbole oben rechts."), systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section(tr("Aufräumen")) {
                    Toggle(tr("Selten genutzte Symbole ins Notch-Island-Menü"), isOn: $enabled)
                    Text(tr("Wichtige Symbole bleiben oben rechts, selten genutzte verschwinden in den macOS-Überlauf. Erreichbar sind sie über das Notch-Island-Symbol ganz rechts – so liegt nichts mehr direkt neben der Notch unter der Insel."))
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(tr("Jetzt anordnen")) {
                            enabled = true
                            message = tr("Wird angeordnet …")
                            mb.arrange { message = $0; tick += 1 }
                        }
                        .disabled(mb.busy || !AXIsProcessTrusted())
                        if mb.busy { ProgressView().controlSize(.small) }
                        if let m = message { Text(m).font(.caption).foregroundStyle(.secondary) }
                    }
                    if mb.pillMode {
                        Text(tr("Platzhalter: Solange die Insel etwas zeigt, hält eine leere Live-Aktivität neben der Notch den Platz frei – alles Übrige bleibt rechtsbündig, und die Insel muss nicht ausweichen. Im Ruhezustand übernimmt ein unsichtbarer Platzhalter in der Leiste."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(tr("Beim Anordnen bewegt sich der Mauszeiger kurz (Symbole werden mit ⌘ verschoben). Neue Apps später einfach erneut anordnen."))
                        .font(.caption).foregroundStyle(.secondary)
                    if !AXIsProcessTrusted() {
                        Label(tr("Bedienungshilfen-Freigabe fehlt (Einstellungen › Berechtigungen)"), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }

                Section(tr("Symbole nach Wichtigkeit")) {
                    if mb.entries.isEmpty {
                        Text(tr("Keine Symbole gefunden")).foregroundStyle(.secondary)
                    }
                    ForEach(sorted, id: \.id) { e in row(e) }
                    Text(tr("„Automatisch“: oft angeklickt (3× in 14 Tagen) → oben; bekannte Hintergrund-Helfer oder 7 Tage nicht angeklickt → ins Menü. Notch Island zählt dafür nur Klicks auf die Symbole."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .id(tick)
        .onAppear { mb.refresh() }
        .onReceive(refresh) { _ in if !mb.busy { mb.refresh() } }
    }

    private var sorted: [BarEntry] {
        mb.entries.sorted { a, b in
            let pa = mb.placement(a) == .top, pb = mb.placement(b) == .top
            if pa != pb { return pa }
            return mb.clicks(a.bundleID) > mb.clicks(b.bundleID)
        }
    }

    @ViewBuilder private func row(_ e: BarEntry) -> some View {
        let auto = mb.autoPlacement(e)
        HStack(spacing: 10) {
            Image(nsImage: MenuBarManager.icon(for: e)).resizable().frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.name)
                Text("\(e.hidden ? tr("ausgeblendet") : tr("sichtbar")) · \(tr("\(mb.clicks(e.bundleID)) Klicks")) · \(mb.reason(e))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: Binding(get: { mb.override(e.bundleID) }, set: { mb.setOverride(e.bundleID, $0); tick += 1 })) {
                Text(auto == .top ? tr("Automatisch (oben)") : tr("Automatisch (Menü)")).tag(MenuBarManager.Placement.auto)
                Text(tr("Immer oben")).tag(MenuBarManager.Placement.top)
                Text(tr("Ins Menü")).tag(MenuBarManager.Placement.menu)
            }
            .labelsHidden()
            .frame(width: 190)
        }
    }
}
