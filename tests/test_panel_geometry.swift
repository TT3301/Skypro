import CoreGraphics
import Foundation

@main
struct TestPanelGeometry {
    static func main() {
        let size = CGSize(width: 300, height: 200)
        let screen = CGRect(x: -1440, y: -900, width: 1440, height: 900)
        let visible = CGRect(x: -1400, y: -860, width: 1400, height: 836)
        func frame(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 20, _ h: CGFloat = 20) -> CGRect? {
            PanelGeometry.anchoredFrame(size: size, button: CGRect(x: x, y: y, width: w, height: h),
                                        screen: screen, visible: visible)
        }

        // The button can be above the Dock or just beyond the screen edge.
        precondition(frame(-1440, -22)?.origin == CGPoint(x: -1390, y: -230))
        precondition(frame(-16, -22)?.origin == CGPoint(x: -310, y: -230))
        precondition(frame(-730.5, -24.5) == CGRect(x: -871, y: -231, width: 300, height: 200))
        precondition(frame(-730, -88, 20, 60)?.origin == CGPoint(x: -870, y: -294))
        precondition(frame(-730, -24, 8, 8) != nil)
        precondition(frame(-730, -24, 7, 8) == nil && frame(-730, -24, 8, 7) == nil)
        precondition(frame(-730, -89, 20, 62) == nil && frame(-730, -49) == nil)
        precondition(frame(-1441, -24) == nil && frame(-15, -24) == nil)

        // Oversize panels keep their dimensions and prefer the left and bottom margins.
        let large = CGSize(width: 1500, height: 900)
        let button = CGRect(x: -730, y: -24, width: 20, height: 20)
        let oversized = PanelGeometry.anchoredFrame(size: large, button: button, screen: screen, visible: visible)
        precondition(oversized == CGRect(x: -1390, y: -850, width: 1500, height: 900))

        let main = PanelGeometry.defaultFrame
        precondition(PanelGeometry.anchoredFrame(size: size, button: .zero, screen: main, visible: main) == nil)
        precondition(PanelGeometry.fallbackFrame(size: size, visible: main).origin == CGPoint(x: 1186, y: 734))
        let fractional = CGSize(width: 300.5, height: 200.5)
        precondition(PanelGeometry.fallbackFrame(size: fractional, visible: visible)
                     == CGRect(x: -311, y: -231, width: 300.5, height: 200.5))
        print("[PASS] Panel anchoring, screen edges, negative coordinates and startup fallback")
    }
}
