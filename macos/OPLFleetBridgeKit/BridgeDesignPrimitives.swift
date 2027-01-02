#if os(macOS)
import SwiftUI

/// Shared visual primitives across `FleetBridgeViews` and `FleetConsoleViews`.
struct BridgeCardModifier: ViewModifier {
    let isDark: Bool
    var cornerRadius: CGFloat = 12
    var padding: CGFloat? = 14
    var fillOverride: Color? = nil
    var borderOverride: Color? = nil
    var lineWidth: CGFloat = 0.75

    func body(content: Content) -> some View {
        let fill = fillOverride ?? FleetConsolePalette.cardFill(isDark: isDark)
        let border = borderOverride ?? FleetConsolePalette.subtleBorder(isDark: isDark)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if let padding { content.padding(padding) } else { content }
        }
        .background(fill, in: shape)
        .overlay { shape.strokeBorder(border, lineWidth: lineWidth) }
    }
}

struct BridgeBadgePill: View {
    let text: String
    let tint: Color
    let isDark: Bool
    var icon: String? = nil
    var fontSize: CGFloat = 10.5
    var horizontalPadding: CGFloat = 7.5
    var verticalPadding: CGFloat = 2.5
    var monospaced: Bool = false
    var neutralWhenSecondary: Bool = false

    var body: some View {
        let bg = (neutralWhenSecondary && tint == .secondary)
            ? (isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045))
            : tint.opacity(isDark ? 0.18 : 0.11)
        HStack(spacing: icon == nil ? 0 : 4) {
            if let icon {
                Image(systemName: icon).font(.system(size: max(8.5, fontSize - 1.5), weight: .bold))
            }
            Text(text)
                .font(.system(size: fontSize, weight: .semibold, design: monospaced ? .monospaced : .default).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(bg, in: Capsule())
    }
}

struct BridgeRowWell: ViewModifier {
    let isDark: Bool
    var cornerRadius: CGFloat = 8
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 7
    var fillOverride: Color? = nil

    func body(content: Content) -> some View {
        let fill = fillOverride ?? (isDark ? Color.white.opacity(0.04) : Color(red: 0.962, green: 0.970, blue: 0.985))
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct BridgeDividerLine: View {
    let isDark: Bool
    var vertical: Bool = false

    var body: some View {
        Rectangle()
            .fill(FleetConsolePalette.subtleBorder(isDark: isDark))
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

extension View {
    func bridgeCard(isDark: Bool, cornerRadius: CGFloat = 12, padding: CGFloat? = 14, fill: Color? = nil, border: Color? = nil, lineWidth: CGFloat = 0.75) -> some View {
        modifier(BridgeCardModifier(isDark: isDark, cornerRadius: cornerRadius, padding: padding, fillOverride: fill, borderOverride: border, lineWidth: lineWidth))
    }

    func bridgeRowWell(isDark: Bool, cornerRadius: CGFloat = 8, hPad: CGFloat = 10, vPad: CGFloat = 7, fill: Color? = nil) -> some View {
        modifier(BridgeRowWell(isDark: isDark, cornerRadius: cornerRadius, horizontalPadding: hPad, verticalPadding: vPad, fillOverride: fill))
    }

    func bridgeSelectableRow(selected: Bool, accent: Color, isDark: Bool, cornerRadius: CGFloat = 10) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return padding(10)
            .background(selected ? FleetConsolePalette.cardFill(isDark: isDark) : (isDark ? Color.white.opacity(0.035) : Color.white.opacity(0.65)), in: shape)
            .overlay { shape.strokeBorder(selected ? accent.opacity(isDark ? 0.48 : 0.34) : FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: selected ? 1.1 : 0.65) }
            .contentShape(shape)
    }
}
#endif
