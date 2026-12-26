import SwiftUI
import TaipoIOSShared
import UIKit

/// Spec 063 colors; contrast is computed in `IOSKeyboardUsageTests`.
enum KeyboardUsageColors {
    /// The usage line on the spacebar keycap. The pressed keycap (`GboardPalette.keyPressedBackground`) is nearer to the text.
    static func line(_ level: KeyboardUsage.Level, dark: Bool, pressed: Bool = false) -> UInt32 {
        switch level {
        case .normal where pressed && dark: 0xFFFFFF
        case .warning where pressed: dark ? 0xFFF1E0 : 0x92400E
        case .critical where pressed && dark: 0xFFEDED
        case .normal: dark ? 0xC7CCD4 : 0x475569
        case .warning: dark ? 0xFDBA74 : 0xB45309
        case .critical: dark ? 0xFCA5A5 : 0xB91C1C
        }
    }
}

/// Spec 063 US1 and US2: the model name, the CPU and the memory in the lower left corner of the spacebar, under its label.
/// It takes no touches and VoiceOver skips it.
struct KeyboardUsageLine: View {
    static let fontSize: CGFloat = 9
    static let leading: CGFloat = 5, trailing: CGFloat = 2
    static let minimumScale: CGFloat = 0.8
    /// Room is kept for this reading, so the name does not change while the numbers do.
    static let widest = KeyboardUsage(cpuPercent: 188, memoryMB: 88, remainingMB: 88)

    @ObservedObject var monitor: KeyboardUsageMonitor
    let modelName: String
    let colorScheme: ColorScheme
    var isPressed = false

    var body: some View {
        GeometryReader { key in
            if let usage = monitor.usage {
                Text(Self.text(usage, modelName: modelName, keyWidth: key.size.width))
                    .font(.system(size: Self.fontSize, weight: usage.level == .critical ? .bold : .regular).monospacedDigit())
                    .foregroundStyle(Color(hex: KeyboardUsageColors.line(usage.level, dark: colorScheme == .dark, pressed: isPressed)))
                    .lineLimit(1)
                    .minimumScaleFactor(Self.minimumScale)
                    .padding(.leading, Self.leading)
                    .padding(.trailing, Self.trailing)
                    .padding(.bottom, 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 「v2p9a-30k  CPU 12%  48 MB  餘 22」
    static func text(_ usage: KeyboardUsage, modelName: String, keyWidth: CGFloat) -> String {
        let name = shownName(modelName, keyWidth: keyWidth)
        return name.isEmpty ? usage.text : "\(name)  \(usage.text)"
    }

    /// The name gives way first: 「Clean-Room v2p9a-30k」, else 「v2p9a-30k」, else 「v2p9a」. Then the text gets smaller, and on the
    /// narrowest spacebar only the numbers stay.
    static func shownName(_ name: String, keyWidth: CGFloat) -> String {
        let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
        let room = keyWidth - leading - trailing
        func width(_ name: String) -> CGFloat { ("\(name)  \(widest.text)" as NSString).size(withAttributes: [.font: font]).width }
        let version = name.split(separator: " ").last.map(String.init) ?? ""
        let short = version.split(separator: "-").first.map(String.init) ?? ""
        if let fits = [name, version, short].first(where: { width($0) <= room }) { return fits }
        return width(short) * minimumScale <= room ? short : ""
    }
}
