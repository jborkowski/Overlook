#if os(visionOS)
import SwiftUI

struct VisionWindowSizeButton: View {
    let labeled: Bool
    @Environment(VisionWindowGeometryController.self) private var geometry

    var body: some View {
        @Bindable var geometry = geometry
        Button {
            geometry.isShowingControls.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "aspectratio")
                if labeled {
                    Text("Window Size").lineLimit(1)
                }
            }
            .padding(.horizontal, labeled ? 12 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(geometry.isShowingControls ? Color.accentColor.opacity(0.24) : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Window Size")
        .accessibilityAddTraits(geometry.isShowingControls ? .isSelected : [])
        .popover(isPresented: $geometry.isShowingControls, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SheetHeading(
                        title: "Window Size",
                        symbol: "aspectratio",
                        detail: "Resize the viewer on this Apple Vision Pro.",
                        size: .compact,
                        showsDivider: true
                    )
                    VisionWindowSizeControls()
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: 380, height: 480)
            .presentationCompactAdaptation(.popover)
        }
    }
}

struct VisionWindowSizeControls: View {
    @Environment(VisionWindowGeometryController.self) private var geometry

    var body: some View {
        @Bindable var geometry = geometry
        let windowReady = geometry.currentSize != .zero
        let videoSize = geometry.videoSize

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Dynamic Scaling", isOn: $geometry.isDynamic)
                    .toggleStyle(.switch)
                Text("Keep the window in proportion as you resize it or the video changes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Window") {
                if windowReady {
                    Text("\(dimensions(geometry.currentSize)) points").monospacedDigit()
                } else {
                    Text("Waiting for window")
                }
            }
            LabeledContent("Video") {
                if let videoSize {
                    Text("\(dimensions(videoSize)) pixels").monospacedDigit()
                } else {
                    Text("Waiting for video")
                }
            }

            Text("Size Presets").font(.callout.bold()).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading) {
                ForEach(VisionWindowPreset.allCases) { preset in
                    Button {
                        geometry.apply(preset)
                    } label: {
                        Label(preset.title, systemImage: preset.symbol)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .disabled(preset == .fitToVideo && videoSize == nil)
                }
            }
            .disabled(!windowReady)

            if let failureMessage = geometry.failureMessage {
                Label(failureMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func dimensions(_ size: CGSize) -> String {
        let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0))
        return "\(Double(size.width).formatted(style)) × \(Double(size.height).formatted(style))"
    }
}
#endif
