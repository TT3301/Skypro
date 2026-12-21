import CoreGraphics
import Foundation

enum PanelGeometry {
    static let defaultFrame = CGRect(x: 0, y: 0, width: 1496, height: 940)
    private static let edgeMargin: CGFloat = 10
    private static let barGap: CGFloat = 6

    // AppKit may report a placeholder button until it finishes laying out the menu bar.
    static func anchoredFrame(size: CGSize, button: CGRect, screen: CGRect, visible: CGRect) -> CGRect? {
        guard button.width >= 8, button.height >= 8,
              button.maxY >= visible.maxY - 4, button.minY >= visible.maxY - 64,
              button.minX >= screen.minX, button.maxX <= screen.maxX + 4 else { return nil }

        var x = button.midX - size.width * 0.5
        if x + size.width > visible.maxX - edgeMargin {
            x = visible.maxX - size.width - edgeMargin
        }
        x = max(x, visible.minX + edgeMargin)
        let top = min(button.minY, visible.maxY) - barGap
        let y = max(visible.minY + edgeMargin, top - size.height)
        return CGRect(origin: CGPoint(x: round(x), y: round(y)), size: size)
    }

    static func fallbackFrame(size: CGSize, visible: CGRect) -> CGRect {
        CGRect(x: round(visible.maxX - size.width - edgeMargin),
               y: round(visible.maxY - size.height - barGap),
               width: size.width, height: size.height)
    }
}
