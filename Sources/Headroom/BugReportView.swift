import AppKit
import SwiftUI

struct BugReportSession: Identifiable {
    let id = UUID()
    var report: BugReport
    var preferred: BugReport.Destination?
}

/// Bottom of Settings: two ways to open a pre-filled report after reviewing what will be shared.
struct BugReportSection: View {
    var open: (BugReport.Destination) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Report a bug")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Surface.secondary)
                .padding(.bottom, 4)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("You review everything before it opens")
                    Text("No account needed for Google Form")
                        .font(.system(size: 11))
                        .foregroundStyle(Surface.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    RowActionButton(title: "GitHub", isEnabled: true) { open(.github) }
                    RowActionButton(title: "Google Form", isEnabled: true) { open(.form) }
                }
            }
            .frame(height: 48)
        }
    }
}

/// Shows every field that will be pre-filled, as editable plain text, before opening the browser.
/// Nothing is sent from the app; the person submits it in their browser or cancels here.
struct BugReportSheet: View {
    @State var report: BugReport
    var preferred: BugReport.Destination?
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @Environment(\.dismiss) private var dismiss

    init(session: BugReportSession, openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        _report = State(initialValue: session.report)
        self.preferred = session.preferred
        self.openURL = openURL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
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
                hint: "Optional — or write this in your browser",
                text: $report.whatHappened,
                monospaced: false,
                height: 68)

            HStack(spacing: 8) {
                RowActionButton(title: "Cancel", isEnabled: true) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                let first: (String, BugReport.Destination, Bool) = preferred == .form
                    ? ("GitHub", .github, false)
                    : (preferred == .github ? "Google Form" : "Open Google Form", .form, false)
                let second: (String, BugReport.Destination, Bool) = preferred == .form
                    ? ("Open Google Form", .form, true)
                    : ("Open GitHub", .github, preferred == .github)
                PrimaryReportButton(title: first.0, style: preferred == nil ? .filled : .quiet) { send(first.1) }
                PrimaryReportButton(title: second.0, style: second.2 ? .emphasized : .filled) { send(second.1) }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Surface.primary)
        .padding(24)
        .frame(width: 500)
        .background(Color.black)
    }

    private func fieldRow(_ label: String, text: Binding<String>) -> some View {
        HStack(spacing: 10) {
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
        }
    }

    private func editorBlock(
        _ label: String,
        hint: String? = nil,
        text: Binding<String>,
        monospaced: Bool,
        height: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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
        }
    }

    private func send(_ destination: BugReport.Destination) {
        let url = destination == .github ? report.issueURL() : report.formURL()
        openURL(url)
        dismiss()
    }
}

private struct PrimaryReportButton: View {
    enum Style { case quiet, filled, emphasized }
    var title: String
    var style: Style
    var action: () -> Void
    @State private var isPointed = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: style == .quiet ? .medium : .semibold))
                .foregroundStyle(style == .emphasized ? Color.black : (style == .quiet && !isPointed ? Surface.secondary : Surface.primary))
                .padding(.horizontal, style == .quiet ? 10 : 12)
                .frame(height: 26)
                .background(fill, in: .rect(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(style == .quiet ? Surface.hairline : .clear)
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isPointed = $0 }
        .animation(.easeOut(duration: 0.12), value: isPointed)
    }

    private var fill: Color {
        switch style {
        case .emphasized: Color.white.opacity(isPointed ? 0.86 : 1)
        case .filled: isPointed ? Surface.pressed : Surface.button
        case .quiet: isPointed ? Surface.chosen : Surface.raised
        }
    }
}
