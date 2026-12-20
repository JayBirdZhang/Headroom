import AppKit
import SwiftUI

/// Shows every field that will be pre-filled, as editable plain text, before opening the browser.
/// Nothing is sent from the app; the person submits it in their browser or cancels here.
struct BugReportSheet: View {
    @State var report: BugReport
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @Environment(\.dismiss) private var dismiss

    init(report: BugReport, openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        _report = State(initialValue: report)
        self.openURL = openURL
    }

    var body: some View {
        AnyView(VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Report a bug").font(.figure(20))
                Text("Edit or remove anything below. Headroom sends nothing itself.")
                    .font(.system(size: 12))
                    .foregroundStyle(Surface.secondary)
            }

            VStack(spacing: 8) {
                fieldRow("App", text: $report.appVersion)
                fieldRow("macOS", text: $report.macOSVersion)
                fieldRow("Mac", text: $report.macModel)
            }

            editorBlock("Providers", text: $report.providers, monospaced: true, height: 92)
            editorBlock(
                "What happened",
                hint: "Or write it in your browser",
                text: $report.whatHappened,
                monospaced: false,
                height: 68)

            HStack(spacing: 8) {
                RowActionButton(title: "Cancel", isEnabled: true) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                RowActionButton(title: "Google Form, no account needed", isEnabled: true) { send(report.formURL()) }
                RowActionButton(title: "GitHub", isEnabled: true) { send(report.issueURL()) }
            }
        })
        .font(.system(size: 13))
        .foregroundStyle(Surface.primary)
        .padding(24)
        .frame(width: 500)
        .background(Color.black)
    }

    private func fieldRow(_ label: String, text: Binding<String>) -> AnyView {
        AnyView(HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Surface.secondary)
                .frame(width: 52, alignment: .leading)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Surface.primary)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(Surface.raised, in: .rect(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Surface.hairline) }
        })
    }

    private func editorBlock(
        _ label: String,
        hint: String? = nil,
        text: Binding<String>,
        monospaced: Bool,
        height: CGFloat
    ) -> AnyView {
        AnyView(VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Surface.secondary)
                Spacer()
                if let hint {
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundStyle(Surface.secondary)
                }
            }
            TextEditor(text: text)
                .font(.system(size: monospaced ? 11.5 : 12, design: monospaced ? .monospaced : .default))
                .foregroundStyle(Surface.primary)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: height)
                .background(Surface.raised, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Surface.hairline) }
        })
    }

    private func send(_ url: URL) {
        openURL(url)
        dismiss()
    }
}
