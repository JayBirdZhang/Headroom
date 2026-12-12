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
            Section {
                HStack(spacing: 8) {
                    ForEach(GlanceLayout.allCases) { layout in
                        card(layout.name, isChosen: layout == preferences.layout) { preferences.layout = layout } picture: { picture(layout) }
                    }
                }
                .padding(.vertical, 4)
                LazyVGrid(columns: [GridItem(spacing: 8), GridItem(spacing: 8), GridItem()], spacing: 8) {
                    ForEach(Palette.allCases) { palette in
                        card(palette.name, isChosen: palette == preferences.palette) { preferences.palette = palette } picture: {
                            HStack(spacing: 2) {
                                ForEach(ModelFamily.allCases.filter { $0 != .other }) { family in
                                    RoundedRectangle(cornerRadius: 2).fill(palette.color(family)).frame(width: 16, height: 22)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: { Text("Look") } footer: {
                Text("Each color is a model. Limits don't say which models used them, so the split is estimated from the work done on this Mac.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            }
            Section {
                ForEach(LimitCache.sources) { source in
                    Toggle(isOn: shows(source)) {
                        Text(source.place.map { "\(source.name) in \($0)" } ?? source.name)
                        if source.provider == .gemini { Text("Uses your browser's Google login, so macOS will ask you first") }
                    }
                }
            } header: { Text("Limits in the notch") }
            Section("Behavior") {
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

    /// A choice you can see, drawn with the real colours.
    private func card(_ name: String, isChosen: Bool, choose: @escaping () -> Void, @ViewBuilder picture: () -> some View) -> some View {
        Button(action: choose) {
            VStack(spacing: 8) {
                picture()
                Text(name).font(.system(size: 11, weight: isChosen ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(isChosen ? 0.08 : 0), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(isChosen ? 0.35 : 0.08)) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    /// Three little levels, standing or lying down.
    @ViewBuilder private func picture(_ layout: GlanceLayout) -> some View {
        if layout == .rings {
            ZStack {
                ForEach(0..<20, id: \.self) { i in
                    Capsule()
                        .fill(i < 6 ? preferences.palette.color(.opus) : i < 9 ? preferences.palette.color(.sonnet) : Color.primary.opacity(0.15))
                        .frame(width: 2.5, height: 8)
                        .offset(y: -16)
                        .rotationEffect(.degrees(Double(i) * 18))
                }
            }
            .frame(height: 40)
        } else {
            levels(layout)
        }
    }

    private func levels(_ layout: GlanceLayout) -> some View {
        let isUpright = layout == .meters
        let levels: [(ModelFamily, Int)] = [(.opus, 5), (.sonnet, 2), (.fable, 4)]
        let outer = isUpright ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 6))
        let inner = isUpright ? AnyLayout(VStackLayout(spacing: 1.5)) : AnyLayout(HStackLayout(spacing: 1.5))
        return outer {
            ForEach(levels, id: \.0) { family, level in
                inner {
                    ForEach(0..<8, id: \.self) { i in
                        Rectangle()
                            .fill((isUpright ? 8 - i : i + 1) <= level ? preferences.palette.color(family) : Color.primary.opacity(0.1))
                            .frame(width: isUpright ? 18 : 10, height: isUpright ? 3.5 : 8)
                    }
                }
            }
        }
        .frame(height: 40)
    }
}
