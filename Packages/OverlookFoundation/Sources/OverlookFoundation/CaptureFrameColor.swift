import SwiftUI
#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

public struct CaptureFrameColor: RawRepresentable, Equatable, Sendable {
    public static let preferenceKey = "overlook.captureFrameColor"
    public static let systemGreen = Self(rawValue: -1)

    // The high byte stores transparency. Existing 24-bit sRGB preferences stay fully opaque.
    // -1 continues to mean the adaptive system green.
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = (0...Int(UInt32.max)).contains(rawValue) ? rawValue : -1
    }

    public init?(_ color: Color) {
        #if os(iOS) || os(visionOS)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let components = UIColor(color).cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              components.count == 4 else { return nil }
        let (red, green, blue, alpha) = (components[0], components[1], components[2], components[3])
        #elseif os(macOS)
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let (red, green, blue, alpha) = (rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent)
        #endif
        func byte(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
        let transparency = 255 - byte(alpha)
        let rgbValue = byte(red) << 16 | byte(green) << 8 | byte(blue)
        self.init(rawValue: transparency << 24 | rgbValue)
    }

    private var opacity: Double { Double(255 - (rawValue >> 24)) / 255 }

    public var color: Color {
        guard self != .systemGreen else { return .green }
        return Color(.sRGB, red: Double((rawValue >> 16) & 255) / 255,
                     green: Double((rawValue >> 8) & 255) / 255,
                     blue: Double(rawValue & 255) / 255, opacity: opacity)
    }

    public var label: String {
        guard self != .systemGreen else { return "Default green" }
        let hex = String(format: "#%06X", rawValue & 0xFFFFFF)
        return "\(hex) · \(Int((opacity * 100).rounded()))% opacity"
    }
}
