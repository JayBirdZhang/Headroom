import ServiceManagement
import SwiftUI

/// One short page. Every row changes something you can see.
struct SettingsView: View {
    var model: UsageModel
    var alerts: Alerts?
    @Bindable private var preferences = Preferences.shared
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var asksAboutGemini = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section("Look") {
                Picker("Limits are drawn as", selection: $preferences.layout) {
                    ForEach(GlanceLayout.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack(spacing: 8) {
                    ForEach(Palette.allCases) { palette in
                        Button { preferences.palette = palette } label: { swatch(palette) }.buttonStyle(.plain)
                            .accessibilityAddTraits(palette == preferences.palette ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                ForEach(LimitCache.sources) { source in
                    Toggle(isOn: shows(source)) {
                        Text(source.place.map { "\(source.name) in \($0)" } ?? source.name)
                        if source.provider == .gemini { Text("Uses your browser's Google login, so macOS will ask you first") }
                    }
                }
            } header: { Text("Limits in the notch") }
            Section("Behaviour") {
                Toggle(isOn: $preferences.sendsAlerts) {
                    Text("Warn me when a limit will run out early")
                    Text("Once a week at most for each limit. Antigravity is checked when you open the notch.")
                }
                Toggle("Move the pointer out from behind the notch", isOn: $preferences.movesPointer)
                Toggle("Open at login", isOn: $opensAtLogin)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: preferences.sendsAlerts) { _, on in
            guard on else { alerts?.turnOff(); return }
            Task {
                guard let alerts, await !alerts.turnOn() else { return problem = nil }
                preferences.sendsAlerts = false
                problem = "macOS is blocking notifications. Allow them in System Settings, Notifications."
            }
        }
        .onChange(of: opensAtLogin) { _, on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
                problem = error.localizedDescription
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
        .alert("Read Gemini limits with your browser's login?", isPresented: $asksAboutGemini) {
            Button("Continue") { model.usesGemini = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
                Google has no other way to see them. The app reads the Google cookies your browser saved and sends them \
                only to gemini.google.com, to ask for your limits. It never saves them.

                macOS will ask for your browser's “Safe Storage” key next. Choose Always Allow, or Deny to leave Gemini off.
                """)
        }
    }

    private func shows(_ source: LimitCache.Source) -> Binding<Bool> {
        if source.provider == .gemini {
            return Binding { model.usesGemini } set: { on in if on { asksAboutGemini = true } else { model.usesGemini = false } }
        }
        return Binding { !preferences.hiddenGauges.contains(source.id) } set: { on in
            if on { preferences.hiddenGauges.remove(source.id) } else { preferences.hiddenGauges.insert(source.id) }
        }
    }

    private func swatch(_ palette: Palette) -> some View {
        let isChosen = palette == preferences.palette
        return VStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(ModelFamily.allCases.filter { $0 != .other }) { family in
                    RoundedRectangle(cornerRadius: 2).fill(palette.color(family)).frame(width: 16, height: 22)
                }
            }
            Text(palette.name).font(.system(size: 11, weight: isChosen ? .semibold : .regular))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(isChosen ? 0.08 : 0), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(isChosen ? 0.35 : 0.08)) }
        .contentShape(.rect)
    }
}
