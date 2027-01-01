import SwiftUI
import OverlookFoundation

/// Both the captured video and its Settings preview draw this same frame.
struct CaptureFrame: View {
    @AppStorage(CaptureFrameColor.preferenceKey) private var selection = CaptureFrameColor.systemGreen

    var body: some View {
        Rectangle()
            .strokeBorder(selection.color, lineWidth: 3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct CaptureFrameColorControl: View {
    @AppStorage(CaptureFrameColor.preferenceKey) private var selection = CaptureFrameColor.systemGreen

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                if selection != .systemGreen {
                    Button("Reset to Green") { selection = .systemGreen }
                        .controlSize(.small)
                }
                ColorPicker("Capture frame color", selection: Binding(
                    get: { selection.color },
                    set: { if let choice = CaptureFrameColor($0) { selection = choice } }
                ), supportsOpacity: true)
                .labelsHidden()
                .accessibilityLabel("Capture frame color")
                .accessibilityValue(selection.label)
                .help("Choose the color and opacity of the keyboard capture frame")
            }
        } label: {
            HStack(spacing: 10) {
                HStack(spacing: 0) { Color(white: 0.17); Color(white: 0.83) }
                    .frame(width: 44, height: 26)
                    .overlay { CaptureFrame() }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Capture frame color")
                    Text(selection.label).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
