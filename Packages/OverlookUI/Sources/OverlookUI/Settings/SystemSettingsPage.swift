import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookFoundation

extension WebUISettingsPanel {
    struct ErrorEntry: Identifiable, Hashable {
        let id = UUID()
        let date: Date
        let message: String
    }

    private static let excludedDiagnosticConfigKeys: Set<String> = [
        "language",
        "swap_cmd_ctrl",
        "port_names",
        "got_muted_panel_tip",
        "shortcuts",
        "orientation",
        "stream_quality",
        "video_mode",
        "show_cursor",
        "mouse_polling",
        "mouse_control",
        "relative_sense",
        "scroll_rate",
        "reverse_scrolling",
        "keyboard_control",
        "theme_mode",
        "mouse_jiggle",
        "keymap",
        "is_absolute_mouse",
        "fingerbot_strength",
        "video_processing",
    ]

    @ViewBuilder var diagnosticConfigSection: some View {
        if !diagnosticScalarConfigEntries.isEmpty {
            Section("Device Config Diagnostics") {
                ForEach(diagnosticScalarConfigEntries, id: \.key) { entry in
                    LabeledContent(entry.key, value: entry.value)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var diagnosticScalarConfigEntries: [(key: String, value: String)] {
        guard let storedSystemConfig else { return [] }
        return storedSystemConfig
            .filter { !Self.excludedDiagnosticConfigKeys.contains($0.key) }
            .compactMap { key, rawValue in
                guard let formatted = scalarDisplayValue(rawValue) else { return nil }
                return (key: key, value: formatted)
            }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }

    private func scalarDisplayValue(_ value: JSONValue) -> String? {
        switch value {
        case .bool(let flag): flag ? "True" : "False"
        case .int(let number): String(number)
        case .double(let number): number.formatted(.number.precision(.fractionLength(0...3)))
        case .string(let text): text.isEmpty ? "(empty)" : text
        case .null, .array, .object: nil
        }
    }

    func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(message).lineLimit(3).textSelection(.enabled).help(message)
                HStack(spacing: 14) {
                    Button("Show History…") { showingErrorHistory = true }
                    Button("Copy") { Self.copyToClipboard(message) }
                }
                #if os(iOS) || os(visionOS)
                .buttonStyle(.borderless)
                #elseif os(macOS)
                .buttonStyle(.link)
                #endif
            }
            Spacer()
            Button { self.errorMessage = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss error")
        }
        .padding(14).background(.orange.opacity(0.1))
    }

    @MainActor
    func recordError(_ message: String) {
        errorMessage = message
        errorHistory.insert(ErrorEntry(date: Date(), message: message), at: 0)
        if errorHistory.count > 50 {
            errorHistory.removeLast(errorHistory.count - 50)
        }
    }

    static func copyToClipboard(_ text: String) {
        #if os(iOS) || os(visionOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    struct ErrorHistorySheet: View {
        @Environment(\.dismiss) private var dismiss
        let entries: [ErrorEntry]

        private static let dateFormatter: DateFormatter = {
            let df = DateFormatter()
            df.dateStyle = .short
            df.timeStyle = .medium
            return df
        }()

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeading(
                    title: "Error History",
                    symbol: "exclamationmark.triangle.fill",
                    detail: "\(entries.count) recorded \(entries.count == 1 ? "error" : "errors") from this session.",
                    size: .compact,
                    badgeStyle: AnyShapeStyle(Color.orange.gradient),
                    showsDivider: true
                )

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(Self.dateFormatter.string(from: entry.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }

                PanelFooter {
                    Button("Copy Latest") {
                        if let latest = entries.first?.message { WebUISettingsPanel.copyToClipboard(latest) }
                    }
                    .disabled(entries.isEmpty)
                } actions: {
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(24)
            #if os(iOS) || os(visionOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .presentationSizing(.form)
            #elseif os(macOS)
            .frame(width: 520, height: 380)
            #endif
        }
    }
}
