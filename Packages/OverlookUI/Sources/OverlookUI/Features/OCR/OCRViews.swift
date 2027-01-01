import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookInput
import OverlookOCR

struct OCRSelectionOverlay: View {
    let regions: [TextRegion]
    let selectionRectInView: CGRect?
    let viewSize: CGSize
    let videoSize: CGSize?

    var body: some View {
        let contentRect = InputManager.videoContentRect(viewSize: viewSize, videoSize: videoSize)

        ZStack {
            ForEach(regions) { region in
                let r = regionRectInView(region.boundingBox, contentRect: contentRect)
                Rectangle()
                    .stroke(Color.green.opacity(0.8), lineWidth: 1)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }

            if let selectionRectInView {
                Rectangle()
                    .fill(Color.blue.opacity(0.12))
                    .overlay(
                        Rectangle().stroke(Color.blue.opacity(0.9), lineWidth: 2)
                    )
                    .frame(width: selectionRectInView.width, height: selectionRectInView.height)
                    .position(x: selectionRectInView.midX, y: selectionRectInView.midY)
            }
        }
        .frame(width: viewSize.width, height: viewSize.height)
        .allowsHitTesting(false)
    }

    private func regionRectInView(_ normalizedVisionRect: CGRect, contentRect: CGRect) -> CGRect {
        let x = contentRect.minX + normalizedVisionRect.minX * contentRect.width
        let y = contentRect.minY + (1.0 - normalizedVisionRect.maxY) * contentRect.height
        let width = normalizedVisionRect.width * contentRect.width
        let height = normalizedVisionRect.height * contentRect.height
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

struct OCRResultView: View {
    @Binding var selectedText: String
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(spacing: 20) {
#if os(macOS)
            SheetHeading(title: "Recognized Text", symbol: "text.viewfinder",
                         detail: "Select a passage or copy all the text to this Mac.")

            ScrollView {
                Text(selectedText)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .frame(height: 218)
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(8)

            PanelFooter { actions }
#elseif os(iOS) || os(visionOS)
            VStack(alignment: .leading, spacing: 4) {
                Label("Recognized Text", systemImage: "text.viewfinder")
                    .font(.title2.bold())
                #if os(visionOS)
                Text("Select a passage or copy all the text to this Apple Vision Pro.")
                    .foregroundStyle(.secondary)
                #else
                Text("Select a passage or copy all the text to this iPad.")
                    .foregroundStyle(.secondary)
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SelectableOCRText(text: selectedText)
                .frame(height: 218)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Spacer()
                actions
            }
            .buttonStyle(.bordered)
#endif
        }
        .padding(24)
#if os(macOS)
        .frame(width: 520)
#elseif os(iOS) || os(visionOS)
        .frame(maxWidth: 520)
#endif
    }

    @ViewBuilder
    private var actions: some View {
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Copy All") {
#if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(selectedText, forType: .string)
#elseif os(iOS) || os(visionOS)
            UIPasteboard.general.string = selectedText
#endif
            dismiss()
        }
        .keyboardShortcut(.defaultAction).disabled(selectedText.isEmpty)
    }
}

#if os(iOS) || os(visionOS)
private struct SelectableOCRText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text { uiView.text = text }
    }
}
#endif
